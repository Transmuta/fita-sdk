/**
 * Sending and the queue: gathers, sends and keeps what didn't go out.
 *
 * Sending uses the runtime's `fetch`, with a timeout, and returns what to do: it worked, try again (network, 408,
 * 429, 5xx, with the `Retry-After` when there is one) or give up (the rest of the 4xx: key rejected, plan without the
 * product, invalid body; and a redirect, which is not followed). Giving up means warning once and dropping it:
 * repeating a 401 doesn't fix it and would spend the app's network.
 *
 * The queue gathers items and sends them together, on whichever comes first: 1 s, 500 items or 1 MB. Without a
 * connection, it keeps them up to the cap (10 MB on the server) and tries again after 1 s, 2 s, 4 s… up to 5 min.
 * When full, it drops the lowest priority first (`debug`, then `info`), and errors are the last to go. The timers
 * don't keep the process open.
 */

import { wellFormedJson } from './text.ts';

export type SendResult =
	| { ok: true }
	/**
	 * `keptAlive`: the request had `keepalive` and got no answer. If the page is going away, the browser still delivers
	 * it (`Lane`).
	 */
	| { ok: false; retry: true; retryAfterMs?: number; keptAlive?: true }
	| { ok: false; retry: false; status: number; code: string };

export type Request = { url: string; headers: Record<string, string>; body: string };
export type Transport = (request: Request) => Promise<SendResult>;
export type Gzip = (body: string) => Promise<Uint8Array> | Uint8Array;

const MAX_BACKOFF_MS = 5 * 60_000;
const GZIP_FROM = 1024;
/** What the browser carries in a request with `keepalive`. */
const MAX_KEEPALIVE = 64 * 1024;
/** The longest `setTimeout` delay: above it (`Infinity` included), the timer fires at once. */
const MAX_TIMER_MS = 2 ** 31 - 1;

/** The timeout the app asked for, in a form `setTimeout` understands. */
export const waitMs = (ms: unknown): number => Math.min(MAX_TIMER_MS, Math.max(0, Number(ms) || 0));

function retryAfter(header: string | null | undefined): number | undefined {
	if (!header) return undefined;
	const seconds = Number(header);
	const ms = Number.isFinite(seconds) ? seconds * 1000 : Date.parse(header) - Date.now();
	return Number.isFinite(ms) && ms > 0 ? Math.min(ms, MAX_BACKOFF_MS) : undefined;
}

/** The reason for the rejection, from the response body (`{"error":{"code":"…"}}`), or the status. */
export function refusalCode(status: number, body: string | undefined): string {
	try {
		const code = (JSON.parse(body ?? '') as { error?: { code?: unknown } })?.error?.code;
		if (typeof code === 'string') return code.slice(0, 64);
	} catch {
		// the body isn't JSON
	}
	return `http_${status}`;
}

/** What to do with the response: it worked, try again or give up. Without a response, `status` is 0. */
export function resultOf(status: number, retryHeader?: string | null): SendResult {
	if (status >= 200 && status < 300) return { ok: true };
	if (status >= 300 && status < 400) return { ok: false, retry: false, status, code: 'redirect' };
	if (status === 0 || status === 408 || status === 429 || (status >= 500 && status !== 501)) {
		const wait = retryAfter(retryHeader);
		return wait === undefined
			? { ok: false, retry: true }
			: { ok: false, retry: true, retryAfterMs: wait };
	}
	return { ok: false, retry: false, status, code: `http_${status}` };
}

/** Sending through `fetch`, with a timeout and gzip from 1 KB up. */
export function fetchTransport(options: {
	timeoutMs: number;
	gzip?: Gzip;
	keepalive?: boolean;
	fetch?: typeof fetch;
	/**
	 * Gives up on the request in flight: on exit, with Fita silent, the app's deadline is shorter than the network's.
	 */
	cancel?: () => AbortSignal;
}): Transport {
	// the browser's cap on `keepalive` is for all the requests in flight together
	let keptAlive = 0;
	return async ({ url, headers, body }) => {
		const doFetch = options.fetch ?? globalThis.fetch;
		const sendHeaders: Record<string, string> = { ...headers };
		let payload: string | Uint8Array = body;
		if (options.gzip && body.length >= GZIP_FROM) {
			try {
				payload = await options.gzip(body);
				sendHeaders['content-encoding'] = 'gzip';
			} catch {
				payload = body;
			}
		}
		const bytes = options.keepalive ? new TextEncoder().encode(body).length : 0;
		const keepalive = options.keepalive === true && keptAlive + bytes <= MAX_KEEPALIVE;
		if (keepalive) keptAlive += bytes;
		let response: Response;
		try {
			response = await doFetch(url, {
				method: 'POST',
				headers: sendHeaders,
				body: payload as BodyInit,
				// Safari before 16 doesn't have `timeout`: there, the timeout is the browser's
				signal: options.cancel
					? AbortSignal.any([AbortSignal.timeout(options.timeoutMs), options.cancel()])
					: (AbortSignal.timeout?.(options.timeoutMs) ?? null),
				// a redirect isn't followed (the key doesn't go to another address) and is a rejection, with no retry
				redirect: 'manual',
				// above the cap, the browser always refuses `keepalive`: the queue would try again forever, with the
				// rest stuck behind it
				...(keepalive ? { keepalive } : {})
			});
		} catch {
			return keepalive ? { ok: false, retry: true, keptAlive: true } : { ok: false, retry: true };
		} finally {
			if (keepalive) keptAlive -= bytes;
		}
		const status = response.type === 'opaqueredirect' ? 302 : response.status;
		const result = resultOf(status, response.headers.get('retry-after'));
		// only a rejection gives the reason in the body
		if (result.ok || result.retry || result.code === 'redirect') {
			response.body?.cancel().catch(() => {});
			return result;
		}
		const text = await response.text().catch(() => '');
		return { ...result, code: refusalCode(status, text.slice(0, 4096)) };
	};
}

export type LaneOptions = {
	maxItems: number;
	maxBytes: number;
	maxBuffer: number;
	intervalMs: number;
	/** How many requests may be in flight at once: 1 by default. */
	parallel?: number;
	send: (items: string[]) => Promise<SendResult>;
	onRefused: (status: number, code: string) => void;
	onDropped?: (count: number) => void;
};

type Waiter = { done: (sent: boolean) => void; once: boolean };
/** What waits in the queue: the text in JSON, the priority and when it came in. */
export type Item = { text: string; priority: number; at: number };

function timer(fn: () => void, ms: number): ReturnType<typeof setTimeout> {
	const t = setTimeout(fn, ms);
	(t as { unref?: () => void }).unref?.();
	return t;
}

/** A send queue: logs, errors or events, each with its own. The phone's is `SavedLane`. */
export class Lane {
	protected items: Item[] = [];
	private bytes = 0;
	/** The requests in flight, besides the ones of `leave`. */
	private active = 0;
	/** How many failures so far: what a request does with its answer depends on whether another failed meanwhile. */
	private failures = 0;
	protected closed = false;
	private backoffMs = 0;
	private wakeAt = 0;
	private scheduled: ReturnType<typeof setTimeout> | null = null;
	private waiters: Waiter[] = [];
	/** What is in flight: it stays in the queue until the response, and no other request takes it again. */
	private readonly flying = new Set<Item>();

	protected readonly o: LaneOptions;

	constructor(options: LaneOptions) {
		this.o = options;
	}

	get size(): number {
		return this.items.length;
	}

	/** One more item, already in JSON. `priority`: 0 debug, 1 info, 2 warning, 3 error. */
	push(json: string, priority: number): void {
		if (this.closed) return;
		const text = wellFormedJson(json);
		this.items.push({ text, priority, at: Date.now() });
		this.grow(text.length);
		this.changed();
		if (this.items.length >= this.o.maxItems || this.bytes >= this.o.maxBytes) this.schedule(0);
		else this.schedule(this.o.intervalMs);
	}

	/**
	 * Sends what is in the queue and waits up to `timeoutMs`. With `hold`, the wait keeps the process open: it is the
	 * app's `await fita.close()`, which needs the answer. With `once`, the first failure already answers `false`: the
	 * process is ending, and there is no time to try again.
	 */
	flush(timeoutMs: number, hold = false, once = false): Promise<boolean> {
		if (this.items.length === 0 && this.active === 0) return Promise.resolve(true);
		this.wakeAt = 0;
		if (this.scheduled) clearTimeout(this.scheduled);
		this.scheduled = null;
		// now, and not through a timer: the timer is unref'd, and in `beforeExit` the process would end before it
		this.drain();
		return new Promise((resolve) => {
			let done = false;
			const finish = (value: boolean) => {
				if (done) return;
				done = true;
				resolve(value);
			};
			const wait = waitMs(timeoutMs);
			const t = hold ? setTimeout(() => finish(false), wait) : timer(() => finish(false), wait);
			this.waiters.push({
				once,
				done: (sent) => {
					clearTimeout(t);
					finish(sent);
				}
			});
		});
	}

	/**
	 * The page is going away: one batch goes out now, at this very instant, without waiting for the timer or the
	 * request in flight. After `pagehide` no timer runs, and a `flush` would lose what is in the queue. If the page
	 * comes back and the request failed, the batch is tried again as always.
	 */
	leave(): void {
		const batch = this.take();
		if (batch.length === 0) return;
		void this.ship(batch).then((sent) => {
			if (!sent) this.schedule(0);
			this.wake();
		});
	}

	/** Takes nothing more and doesn't try again; what is already in the queue can still go out through a `flush`. */
	close(): void {
		this.closed = true;
		if (this.scheduled) clearTimeout(this.scheduled);
		this.scheduled = null;
	}

	/** The queue changed (an item came in, left or was dropped). */
	protected changed(): void {}

	/** Keeps in the queue only what `keep` accepts. */
	protected filter(keep: (item: Item) => boolean): void {
		const before = this.items.length;
		this.items = this.items.filter((item) => {
			if (keep(item)) return true;
			this.bytes -= item.text.length;
			return false;
		});
		if (this.items.length !== before) this.changed();
	}

	/** `bytes` more entered the queue. */
	protected grow(bytes: number): void {
		this.bytes += bytes;
		if (this.bytes > this.o.maxBuffer) this.shed();
	}

	// Full: the lowest priority goes, oldest to newest, until the queue is at 90% of the cap.
	private shed(): void {
		const target = this.o.maxBuffer * 0.9;
		const before = this.items.length;
		for (let priority = 0; priority <= 3 && this.bytes > target; priority++)
			this.filter((item) => this.bytes <= target || item.priority !== priority);
		const dropped = before - this.items.length;
		if (dropped > 0) this.o.onDropped?.(dropped);
	}

	protected schedule(ms: number): void {
		if (this.closed) return;
		const at = Math.max(Date.now() + ms, this.wakeAt);
		if (this.scheduled) {
			if (ms > 0) return;
			clearTimeout(this.scheduled);
		}
		this.scheduled = timer(
			() => {
				this.scheduled = null;
				this.drain();
			},
			Math.max(0, at - Date.now())
		);
	}

	/** The next batch, without what is already in flight. */
	protected take(): Item[] {
		const batch: Item[] = [];
		let size = 0;
		for (const item of this.items) {
			if (this.flying.has(item)) continue;
			if (batch.length >= this.o.maxItems) break;
			if (batch.length > 0 && size + item.text.length > this.o.maxBytes) break;
			batch.push(item);
			size += item.text.length;
		}
		return batch;
	}

	/** Sends a batch. `false`: it didn't work, and should be tried again (`wakeAt` says when). */
	private async ship(batch: Item[]): Promise<boolean> {
		for (const item of batch) this.flying.add(item);
		const before = this.failures;
		let result: SendResult;
		try {
			result = await this.o.send(batch.map((item) => item.text));
		} catch {
			result = { ok: false, retry: true };
		}
		// As the page goes away, the browser rejects the request in flight right before `pagehide`, and still delivers
		// it when it had `keepalive`. Back in the queue now, `leave` would send it a second time; after a task, the page
		// that left runs nothing more, and the one that stayed tries again as always.
		if (!result.ok && result.retry && result.keptAlive)
			await new Promise((resolve) => setTimeout(resolve, 0));
		for (const item of batch) this.flying.delete(item);
		if (!result.ok && result.retry) {
			// requests that went together and failed together are one failure: the wait doubles once
			if (this.failures === before) {
				this.failures++;
				this.backoffMs = Math.min(MAX_BACKOFF_MS, this.backoffMs ? this.backoffMs * 2 : 1000);
			}
			this.wakeAt = Math.max(this.wakeAt, Date.now() + (result.retryAfterMs ?? this.backoffMs));
			return false;
		}
		// one that worked doesn't undo the wait another one was told to make in the meantime
		if (this.failures === before) {
			this.backoffMs = 0;
			this.wakeAt = 0;
		}
		const sent = new Set(batch);
		this.filter((item) => !sent.has(item));
		if (!result.ok) this.o.onRefused(result.status, result.code);
		return true;
	}

	/** The queue emptied: whoever was waiting for `flush` goes on. */
	private wake(): void {
		if (this.items.length > 0) return;
		const waiters = this.waiters;
		this.waiters = [];
		for (const waiter of waiters) waiter.done(true);
	}

	/**
	 * Sends what is waiting, up to `parallel` requests at once. After a failure a single one goes, to find out whether
	 * Fita is back, and the others follow it.
	 */
	private drain(): void {
		while (this.active < (this.backoffMs > 0 ? 1 : (this.o.parallel ?? 1))) {
			const batch = this.take();
			if (batch.length === 0) break;
			this.active++;
			const before = this.failures;
			void this.ship(batch).then(() => {
				this.active--;
				if (this.failures === before) this.drain();
				if (this.active === 0) this.settled(this.failures !== before);
			});
		}
	}

	/** Nothing in flight: whoever waits hears how it went, and what failed is scheduled again. */
	private settled(failed: boolean): void {
		if (this.items.length > 0 && (failed || this.wakeAt > Date.now())) {
			for (const waiter of this.waiters.filter((w) => w.once)) waiter.done(false);
			this.waiters = this.waiters.filter((w) => !w.once);
			this.schedule(0);
		}
		this.wake();
	}
}
