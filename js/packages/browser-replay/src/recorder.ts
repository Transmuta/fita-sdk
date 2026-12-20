/**
 * Session replay in the browser: rrweb with every field masked and `data-fita-block` as a gray block,
 * Fita's facts as custom events (the page, the clicks with their position, rage, what was typed only as a
 * number of letters, scrolling, errors, the console and the API requests), sent in chunks of up to 64 KB,
 * one page per chunk, every 5 s, on page change and on close.
 *
 * In `on_error` mode, nothing is sent: the last minute stays in memory (rrweb takes a full snapshot every
 * 30 s, and what comes before the second to last is dropped), and the first error sends that part and starts
 * recording the visit.
 *
 * On a page outside where to record (`./pages.ts`), rrweb does not run at all: nothing of the page stays in memory, an
 * error there does not start recording, and the page still counts, so the next chunk's `view` skips it and the
 * player shows the gap. The next page that is recorded starts again with a full snapshot.
 */

import { record } from '@rrweb/record';
import { watchCalls } from '../../shared/src/calls.ts';
import { watchConsole } from '../../shared/src/console.ts';
import { listen, undoAll } from '../../shared/src/listen.ts';
import { redact, redactText, textOf } from '../../shared/src/redact.ts';
import { attempt, isError, messageOf } from '../../shared/src/safe.ts';
import type { Store } from '../../shared/src/store.ts';
import { cut } from '../../shared/src/text.ts';
import { Actions, type Fact } from './actions.ts';
import type { RrwebEvent } from './chunks.ts';
import { safeUrl } from './clicks.ts';
import type { ReplayConfig, ReplayHandle } from './config.ts';
import { recorded } from './pages.ts';
import { cleaner, maskTextFn, privacyOptions } from './privacy.ts';
import { createSender, type Sender } from './sender.ts';
import {
	claimRecorder,
	counter,
	promoteRecording,
	releaseRecorder,
	SEQ,
	VIEW,
	type Recording,
	type Visit
} from './visit.ts';

const FLUSH_MS = 5_000;
const FLUSH_RAW_BYTES = 256 * 1024;
/** The snapshot goes out soon, compressed: someone closing the tab within 5 s does not take the page with them. */
const FIRST_MS = 1_000;
const TICK_MS = 500;
const MAX_SESSION_MS = 60 * 60_000;
const ERROR_WINDOW_MS = 30_000;
const TEXT_MAX = 500;
const WHERE_MAX = 300;
const PREFIX = '[fita]';

type Options = {
	config: ReplayConfig;
	visit: Visit;
	mode: Recording;
	tab: string;
	storage: Store;
	warn: (message: string, error?: unknown) => void;
};

export class Recorder implements ReplayHandle {
	private buffer: RrwebEvent[] = [];
	private bufferBytes = 0;
	/** Turns rrweb off; it only exists while recording. */
	private stopRrweb: (() => void) | undefined;
	private cleanups: (() => void)[] = [];
	private lastFlush = Date.now();
	/** The current page: each chunk belongs to only one. */
	private page = { view: 0, path: '', title: '', url: '' };
	private personId: string | null = null;
	/** It claimed the visit and listens to the page, even while rrweb is off on a page that is not recorded. */
	private started = false;

	private readonly o: Options;
	private readonly actions: Actions;
	private readonly sender: Sender;
	private readonly nextView: () => number;
	private readonly clean: (event: RrwebEvent) => void;

	constructor(options: Options) {
		const { config, storage, visit, warn } = options;
		this.o = options;
		this.actions = new Actions(config.maskText, (fact) => this.fact(fact));
		this.nextView = counter(storage, VIEW, visit.sessionId);
		this.clean = cleaner(config, (id) => record.mirror.getNode(id));
		this.sender = createSender(
			`${config.host}/v1/replay?key=${encodeURIComponent(config.key)}`,
			counter(storage, SEQ, visit.sessionId),
			warn
		);
	}

	start(): void {
		if (!this.claim() || this.isOver()) return;
		this.started = true;
		this.readPage();
		if (this.here()) {
			this.startRrweb();
			this.openPage();
		}
		this.listen();
	}

	/**
	 * The page changed (SPA): closes the chunk of the page that ended and opens the new one with a full snapshot. Into a
	 * page that is not recorded, rrweb stops, and what it kept in memory is thrown away.
	 */
	navigate(): void {
		if (!this.started) return;
		if (this.stopRrweb) this.leave();
		this.actions.newPage();
		this.readPage();
		if (!this.here()) {
			this.stopRrweb?.();
			this.stopRrweb = undefined;
			this.take();
			return;
		}
		if (this.stopRrweb) record.takeFullSnapshot(true);
		else this.startRrweb();
		this.openPage();
	}

	identify(personId: string): void {
		this.personId = personId;
	}

	/**
	 * An error on the page (`where`: the file and line): goes on the timeline and, in `on_error` mode, starts recording
	 * the visit.
	 */
	error(message: string, where = ''): void {
		// on a page that is not recorded, nothing of it goes, not even the error
		if (!this.stopRrweb) return;
		this.fact({
			kind: 'error',
			message: cut(redactText(message, this.o.config.policy), TEXT_MAX),
			where: cut(where, WHERE_MAX)
		});
		if (this.o.mode !== 'on_error') return;
		this.o.mode = 'record';
		promoteRecording(this.o.storage, this.o.visit.sessionId);
		this.send();
	}

	/** Stops recording. `discard`: the user withdrew consent, and what was stored is not sent. */
	stop(discard: boolean): void {
		if (discard) this.take();
		else this.send(true);
		this.end();
	}

	/** Sends what was gathered, now. */
	flush(): void {
		this.send(true);
	}

	// ── what goes out ───────────────────────────────────────────────────────

	/** Sends what was gathered. `final`: the page is changing, closing or leaving the screen, and it goes right away. */
	private send(final = false): void {
		this.lastFlush = Date.now();
		if (this.o.mode !== 'record' || !this.buffer.length || !this.claim()) return;
		const { config, visit } = this.o;
		const { view, url, path, title } = this.page;
		const envelope = {
			session_id: visit.sessionId,
			visitor_id: visit.visitorId,
			person_id: this.personId,
			env: config.env,
			view,
			started_at: visit.startedAt,
			url: redactText(url, config.policy),
			path: redactText(path, config.policy),
			title: redactText(title, config.policy),
			mask_text: config.maskText,
			block_media: config.blockMedia
		};
		this.sender(this.take(), envelope, final);
	}

	// ── the page ────────────────────────────────────────────────────────────

	/** Is the current page recorded? */
	private here(): boolean {
		return recorded(this.page.path, this.o.config);
	}

	private startRrweb(): void {
		this.stopRrweb = record({
			emit: (event: RrwebEvent, checkout?: boolean) => this.collect(event, checkout),
			...privacyOptions(this.o.config),
			// an error inside rrweb, or in the redaction, loses only the event: it does not become an error of the site
			errorHandler: () => true,
			recordCanvas: false,
			collectFonts: false,
			inlineImages: false,
			sampling: { mousemove: 50, scroll: 150, media: 800, input: 'last' },
			...(this.o.mode === 'on_error' ? { checkoutEveryNms: ERROR_WINDOW_MS } : {})
		});
	}

	private readPage(): void {
		const { title } = document;
		this.page = {
			view: this.nextView(),
			path: location.pathname,
			url: location.href,
			// text from the page, hidden like the page
			title: this.o.config.maskText ? maskTextFn(title, null) : title
		};
	}

	private openPage(): void {
		this.fact({ kind: 'nav', path: this.page.path, title: this.page.title });
		setTimeout(() => this.send(), FIRST_MS);
	}

	/** The page closes or changes: its scrolling and what is left. */
	private leave(): void {
		this.actions.endPage();
		this.send(true);
	}

	// ── what comes in ───────────────────────────────────────────────────────

	private collect(event: RrwebEvent, checkout?: boolean): void {
		if (this.o.mode === 'on_error' && checkout) this.trim();
		this.clean(event);
		this.buffer.push(event);
		this.bufferBytes += JSON.stringify(event).length;
		if (this.o.mode === 'record' && this.bufferBytes > FLUSH_RAW_BYTES) this.send();
	}

	/** Keeps only what comes since the previous snapshot: the last minute, at most. */
	private trim(): void {
		const last = this.buffer.findLastIndex((e) => e.type === 2);
		const meta = last > 0 && this.buffer[last - 1]?.type === 4 ? last - 1 : last;
		if (meta <= 0) return;
		this.buffer = this.buffer.slice(meta);
		this.bufferBytes = this.buffer.reduce((n, e) => n + JSON.stringify(e).length, 0);
	}

	// the timeline carries the site's text (errors, the console, URLs): the same redaction as the logs
	private fact(fact: Fact): void {
		try {
			record.addCustomEvent('fita', redact(fact, this.o.config.policy));
		} catch {
			// rrweb has not started yet or has already stopped
		}
	}

	private listen(): void {
		const timer = setInterval(() => this.tick(), TICK_MS);
		this.cleanups = [
			() => clearInterval(timer),
			listen(window, 'error', (e: ErrorEvent) =>
				this.error(e.message || 'error', e.filename ? `${e.filename}:${e.lineno}` : '')
			),
			listen(window, 'unhandledrejection', ({ reason }: PromiseRejectionEvent) => {
				const message = attempt(() => (reason as { message?: unknown }).message, undefined);
				this.error(messageOf(message ?? reason));
			}),
			listen(document, 'visibilitychange', () => {
				if (document.visibilityState === 'hidden') this.send(true);
			}),
			listen(window, 'pagehide', () => {
				this.leave();
				this.release();
			}),
			this.actions.watch(),
			this.watchConsole(),
			this.watchCalls()
		];
	}

	private watchConsole(): () => void {
		const { policy } = this.o.config;
		return watchConsole(
			console,
			(level) => level === 'warn' || level === 'error',
			(level, args) => {
				// the SDK's own warnings
				if (typeof args[0] === 'string' && args[0].startsWith(PREFIX)) return;
				const text = args
					.map((arg) => (isError(arg) ? messageOf(arg) : textOf(arg, policy)))
					.join(' ');
				this.fact({ kind: 'console', level, text: cut(redactText(text, policy), TEXT_MAX) });
			}
		);
	}

	private watchCalls(): () => void {
		return watchCalls(window, ({ method, url }) => {
			if (url.startsWith(this.o.config.host)) return undefined;
			const started = performance.now();
			return {
				end: (status) =>
					this.fact({
						kind: 'api',
						method,
						url: safeUrl(url, location.origin, this.o.config.policy),
						status,
						ms: Math.round(performance.now() - started)
					})
			};
		});
	}

	private tick(): void {
		// on a page that is not recorded nothing is sent: the visit stays with this tab all the same
		if (!this.stopRrweb) this.claim();
		this.actions.endRage();
		if (this.isOver()) {
			this.send();
			this.end();
		} else if (this.o.mode === 'record' && Date.now() - this.lastFlush >= FLUSH_MS) this.send();
	}

	// ── its lifetime ────────────────────────────────────────────────────────

	private claim(): boolean {
		const { storage, visit, tab } = this.o;
		return claimRecorder(storage, visit.sessionId, tab, Date.now());
	}

	private release(): void {
		releaseRecorder(this.o.storage, this.o.tab);
	}

	private isOver(): boolean {
		return Date.now() - this.o.visit.startedAt > MAX_SESSION_MS;
	}

	private take(): RrwebEvent[] {
		const events = this.buffer;
		this.buffer = [];
		this.bufferBytes = 0;
		return events;
	}

	/** Turns off everything that listens to the page: a visit that consents again starts another recording from zero. */
	private end(): void {
		undoAll(this.cleanups);
		this.stopRrweb?.();
		this.stopRrweb = undefined;
		this.started = false;
		this.release();
	}
}
