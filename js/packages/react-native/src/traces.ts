/**
 * The spans of the device (contract/device_spans.json): how the app started, the screen until its first drawing and the
 * request, also the one that never reached the server. Each is a trace of its own, and the id of its span starts with
 * the device's mark: it is how Fita knows that the server's entry span is a root. Without the mark, the request
 * disappears from the Requests list.
 *
 * What goes is decided at the end of each one: with consent, the ones sampled by the trace's id (`contract/traces.json`,
 * the same cut as the server) and, always, the failed request. Until Fita says how much to send, the first ones wait in
 * memory.
 */

import { sampled } from '../../shared/src/sampling.ts';
import { wellFormedJson } from '../../shared/src/text.ts';
import type { Device } from './device.ts';
import { cleanAddress, screenTemplate } from './urls.ts';
import type { Visit } from './visit.ts';

const MARK = 'f17af17a';
/** How many wait in memory for Fita's answer. */
const MAX_HELD = 30;

export type Happened =
	/** Measured by the native module (`starts.ts`). */
	| { kind: 'app.start'; start: 'cold' | 'warm'; ms: number }
	| { kind: 'screen'; screen: string; ms: number }
	| {
			kind: 'request';
			method: string;
			url: string;
			screen?: string | undefined;
			ms: number;
			status?: number;
			/** Why there was no answer. In JavaScript, only `timeout`, `network` and `abort` can be told apart. */
			failure?: string | undefined;
	  };

export type Ids = { traceId: string; spanId: string };

export type Span = {
	name: string;
	/** ms since 1970 */
	start: number;
	ms: number;
	/** A failed request: it goes whatever the sampling says. */
	error: boolean;
	attributes: Record<string, string | number>;
};

/** What happened, as a span, already without what cannot leave the device. `undefined`: it is not one. */
export function spanOf(what: Happened, start: number, sessionId: string): Span | undefined {
	const own = { start, ms: Math.max(0, what.ms), error: false };
	const session = { 'session.id': sessionId };
	if (what.kind === 'app.start')
		return {
			...own,
			name: `app.start ${what.start}`,
			attributes: { 'fita.action': what.kind, 'fita.start': what.start, ...session }
		};
	const page = screenTemplate(what.screen);
	if (what.kind === 'screen')
		return page
			? {
					...own,
					name: `screen ${page}`,
					attributes: { 'fita.action': what.kind, 'fita.page': page, ...session }
				}
			: undefined;
	const address = cleanAddress(what.url);
	if (!address) return undefined;
	const { method, status = 0 } = what;
	const failure = status ? undefined : (what.failure ?? 'network');
	return {
		...own,
		name: `${method} ${address.path}`,
		error: status >= 500 || (failure !== undefined && failure !== 'abort'),
		attributes: {
			'fita.action': what.kind,
			...(page ? { 'fita.page': page } : {}),
			'http.request.method': method,
			'url.full': address.url,
			...(status ? { 'http.response.status_code': status } : {}),
			...(failure ? { 'error.type': failure } : {}),
			...session
		}
	};
}

const pairs = (o: Record<string, unknown>) =>
	Object.entries(o)
		.filter(([, value]) => value !== undefined && value !== '')
		.map(([key, value]) => ({
			key,
			// OTLP writes a whole number as text
			value: typeof value === 'number' ? { intValue: `${value}` } : { stringValue: String(value) }
		}));

// from ms with a fraction to nanoseconds as text: the whole number does not fit in JavaScript
const nanos = (ms: number) => `${Math.round(ms * 1000)}000`;

/**
 * The span as OTLP in JSON. The texts are the ones left by the redaction (`clean`); the ids, the times and whether it
 * failed are the SDK's own.
 */
export function toOtlp(clean: Record<string, unknown>, ids: Ids, own: Span): string {
	const attributes = clean['attributes'];
	return JSON.stringify({
		...ids,
		parentSpanId: '',
		name: String(clean['name']),
		kind: own.attributes['fita.action'] === 'request' ? 3 : 1,
		startTimeUnixNano: nanos(own.start),
		endTimeUnixNano: nanos(own.start + own.ms),
		attributes: pairs(attributes && typeof attributes === 'object' ? { ...attributes } : {}),
		...(own.error ? { status: { code: 2 } } : {})
	});
}

/** The request: the queued spans in a single body, with the app on top. */
export function otlpBody(spans: string[], resource: Record<string, unknown>): string {
	const attributes = wellFormedJson(JSON.stringify(pairs(resource)));
	return `{"resourceSpans":[{"resource":{"attributes":${attributes}},"scopeSpans":[{"spans":[${spans.join(',')}]}]}]}`;
}

/** A request in progress: the header it may carry, and its end. */
export type Call = {
	traceparent: string;
	/** Only the first end counts: React Native calls the listeners of a reused `XMLHttpRequest` again. */
	end(status: number, failure?: string): void;
};

export class Tracer {
	/** The fraction, from Fita; `null` while it has not answered. */
	private rate: number | null = null;
	private stopped = false;
	private held: [Ids, Span][] = [];
	private readonly visit: Visit;
	private readonly device: Device;
	private readonly clock: () => number;
	private readonly send: (ids: Ids, span: Span) => void;

	/** `clock` counts ms and never goes back: the device's time may change in the middle of a request. */
	constructor(
		visit: Visit,
		device: Device,
		clock: () => number,
		send: (ids: Ids, span: Span) => void
	) {
		this.visit = visit;
		this.device = device;
		this.clock = clock;
		this.send = send;
	}

	/** Is what happens now worth measuring? Without consent, off, or with a rate of 0, no. */
	get measures(): boolean {
		return !this.stopped && this.visit.consented && this.rate !== 0;
	}

	/** Fita answered how much to send: what was waiting goes or is thrown away. */
	setRate(rate: number): void {
		if (this.stopped) return;
		this.rate = rate;
		for (const [ids, span] of this.held.splice(0)) this.finish(ids, span);
	}

	/** Off until the app is opened again: turned off in the project, or in the code. */
	stop(): void {
		this.stopped = true;
		this.drop();
	}

	/** Throws away what was waiting (consent withdrawn). */
	drop(): void {
		this.held = [];
	}

	/** A request is about to go out. */
	request(method: string, url: string): Call {
		const ids = this.newIds();
		const start = Date.now();
		const from = this.clock();
		const { screen } = this.visit;
		let ended = false;
		return {
			traceparent: `00-${ids.traceId}-${ids.spanId}-01`,
			end: (status, failure) => {
				if (ended) return;
				ended = true;
				const ms = this.clock() - from;
				this.add({ kind: 'request', method, url, screen, ms, status, failure }, start, ids);
			}
		};
	}

	/** The app opened, `ms` until its first drawing. */
	start(kind: 'cold' | 'warm', start: number, ms: number): void {
		this.add({ kind: 'app.start', start: kind, ms }, start);
	}

	/** A screen had its first drawing, `ms` after what brought it. */
	screen(screen: string, start: number, ms: number): void {
		this.add({ kind: 'screen', screen, ms }, start);
	}

	private newIds(): Ids {
		return { traceId: this.device.hex(32), spanId: `${MARK}${this.device.hex(8)}` };
	}

	private add(what: Happened, start: number, ids?: Ids): void {
		if (!this.measures) return;
		const span = spanOf(what, start, this.visit.sessionId);
		if (span) this.finish(ids ?? this.newIds(), span);
	}

	private finish(ids: Ids, span: Span): void {
		if (this.rate === null) {
			if (this.held.length < MAX_HELD) this.held.push([ids, span]);
		} else if (this.rate > 0 && (span.error || sampled(ids.traceId, this.rate)))
			this.send(ids, span);
	}
}
