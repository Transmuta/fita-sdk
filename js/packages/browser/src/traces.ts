/**
 * The traces that start in the browser. **A trace is a request**, as on the server: what the user did
 * (loaded the page, changed screens, clicked), the request that came out of it and, on the other side of
 * the `traceparent`, what the server did. Two requests from the same click are two traces, each with the
 * click on top. The page load has a trace of its own, with the document.
 *
 * The `traceparent` always goes on requests to the site itself, with traces on or off, and always flagged
 * (`-01`): a server with another OpenTelemetry, which follows the flag, would lose its own traces. What the
 * browser sends to Fita is decided here, at the end of the request: the ones sampled by `trace_id`
 * (`contract/traces.json`, the same cut as the server) and, always, the one of a failed request: that is
 * what the server also sends outside the sampling, and the trace arrives whole from both sides.
 *
 * The id of every span here starts with `f17af17a` (`contract/browser.json`): that is how Fita knows that
 * the server's request came from a browser.
 */

import { randomHex } from '../../shared/src/errors.ts';
import { sampled } from '../../shared/src/sampling.ts';
import { cleanUrl } from './crumbs.ts';

export type Action = 'pageload' | 'navigation' | 'click';
export type Span = {
	name: string;
	trace_id: string;
	span_id: string;
	parent_span_id: string;
	/** ms since 1970, with a fraction */
	start: number;
	duration: number;
	error: boolean;
	attributes: Record<string, string | number>;
};

const MARK = 'f17af17a';
/** For how long after a click or a screen change a request still belongs to it. */
const WINDOW_MS = { click: 1000, navigation: 3000, pageload: 1000 };
/** What waits for the answer with Fita's settings: traces, not spans. */
const MAX_HELD = 30;

const spanId = () => MARK + randomHex(4);

/** Now, on the device's clock, with the precision of `performance`. */
const now = () => performance.timeOrigin + performance.now();

/** The whole URL, without the query and the `#`. */
function address(url: string): string {
	const clean = cleanUrl(url);
	return clean.startsWith('/') ? location.origin + clean : clean;
}

/** A request in progress: the header that goes on it, and its end. */
export type Call = {
	traceparent: string;
	/** `failure`: why no response came (`network`, `timeout`), or `abort`, which is not an error. */
	end(status: number, failure?: string): void;
};

export class Tracer {
	private action: { type: Action; target: string; page: string; start: number; until: number };
	/** The fraction, from Fita; `null` while it has not answered. */
	private rate: number | null = null;
	private held: Span[][] = [];
	private readonly send: (spans: Span[]) => void;
	/** The page the site opened on, for the trace of the page load. */
	private readonly landing = location.pathname;

	constructor(send: (spans: Span[]) => void) {
		this.send = send;
		this.action = {
			type: 'pageload',
			target: '',
			page: location.pathname,
			start: performance.timeOrigin,
			until: document.readyState === 'complete' ? now() + WINDOW_MS.pageload : Infinity
		};
	}

	/** Fita answered how much to measure: what was waiting is sent or thrown away. */
	setRate(rate: number): void {
		// turned off in the code, or rejected by Fita: the answer with the settings does not turn it back on
		if (this.rate === 0) return;
		this.rate = rate;
		for (const spans of this.held.splice(0)) this.finish(spans);
	}

	/** Throws away what was waiting (consent withdrawn). */
	drop(): void {
		this.held = [];
	}

	/** The user did something: the requests that go out right after belong to it. */
	begin(type: Action, target = ''): void {
		const at = now();
		// a click that changes screens is still the beginning
		if (type === 'navigation' && this.action.type === 'click' && at < this.action.until) return;
		this.action = {
			type,
			target,
			page: location.pathname,
			start: at,
			until: at + WINDOW_MS[type]
		};
	}

	/** A request is about to go out to the site itself. */
	request(method: string, url: string): Call {
		const trace_id = randomHex(16);
		const span_id = spanId();
		const start = now();
		const action = start < this.action.until ? this.action : null;
		const page = location.pathname;
		return {
			traceparent: `00-${trace_id}-${span_id}-01`,
			end: (status, failure) => {
				if (this.rate === 0) return;
				const end = now();
				const error = status >= 500 || (status === 0 && failure !== 'abort');
				const path = cleanUrl(url);
				const call: Span = {
					name: `${method} ${path}`,
					trace_id,
					span_id,
					parent_span_id: '',
					start,
					duration: end - start,
					error,
					attributes: {
						'fita.action': 'request',
						'fita.page': page,
						'http.request.method': method,
						'url.full': address(url),
						...(status ? { 'http.response.status_code': status } : {}),
						...(failure ? { 'error.type': failure } : {})
					}
				};
				if (!action) return this.finish([call]);
				call.parent_span_id = spanId();
				this.finish([this.root(action, trace_id, call.parent_span_id, end - action.start), call]);
			}
		};
	}

	/**
	 * The page loaded: its trace, with the document, from the browser itself (Navigation Timing). Requests up
	 * to 1 s later still belong to the page load.
	 */
	loaded(): void {
		if (this.action.type === 'pageload') this.action.until = now() + WINDOW_MS.pageload;
		const t = performance.getEntriesByType?.('navigation')[0] as
			(PerformanceNavigationTiming & { responseStatus?: number }) | undefined;
		if (!t || !(t.loadEventEnd > 0) || this.rate === 0) return;
		const trace_id = randomHex(16);
		const origin = performance.timeOrigin;
		const status = t.responseStatus ?? 0;
		const action = { type: 'pageload' as const, target: '', page: this.landing, start: origin };
		const root = this.root(action, trace_id, spanId(), t.loadEventEnd);
		const path = cleanUrl(t.name);
		this.finish([
			root,
			{
				name: `GET ${path}`,
				trace_id,
				span_id: spanId(),
				parent_span_id: root.span_id,
				start: origin + t.requestStart,
				duration: Math.max(0, t.responseEnd - t.requestStart),
				error: status >= 500,
				attributes: {
					'fita.action': 'document',
					'fita.page': action.page,
					'http.request.method': 'GET',
					'url.full': address(t.name),
					...(status ? { 'http.response.status_code': status } : {})
				}
			}
		]);
	}

	private root(
		action: { type: Action; target: string; page: string; start: number },
		trace_id: string,
		span_id: string,
		duration: number
	): Span {
		return {
			name: `${action.type} ${action.target || action.page}`,
			trace_id,
			span_id,
			parent_span_id: '',
			start: action.start,
			duration,
			error: false,
			attributes: {
				'fita.action': action.type,
				'fita.page': action.page,
				...(action.target ? { 'fita.target': action.target } : {})
			}
		};
	}

	private finish(spans: Span[]): void {
		if (this.rate === null) {
			if (this.held.length < MAX_HELD) this.held.push(spans);
			return;
		}
		if (!(this.rate > 0)) return;
		if (spans.some((s) => s.error) || sampled(spans[0]!.trace_id, this.rate)) this.send(spans);
	}
}

const value = (v: unknown) =>
	typeof v === 'number' ? { intValue: Math.round(v) } : { stringValue: String(v) };
const pairs = (o: Record<string, unknown>) =>
	Object.entries(o)
		.filter(([, v]) => v !== undefined && v !== '')
		.map(([key, v]) => ({ key, value: value(v) }));
// from ms with a fraction to nanoseconds as text: the whole number does not fit in JavaScript
const nanos = (ms: number) => `${Math.round(ms * 1000)}000`;

/** The span, already redacted, as OTLP in JSON. */
export function toOtlp(span: Record<string, unknown>): string {
	const s = span as unknown as Span;
	return JSON.stringify({
		traceId: s.trace_id,
		spanId: s.span_id,
		parentSpanId: s.parent_span_id,
		name: s.name,
		kind: s.attributes?.['http.request.method'] ? 3 : 1,
		startTimeUnixNano: nanos(s.start),
		endTimeUnixNano: nanos(s.start + s.duration),
		attributes: pairs(s.attributes ?? {}),
		...(s.error ? { status: { code: 2 } } : {})
	});
}

/** The request: the queued spans in a single body, with the site on top. */
export function otlpBody(spans: string[], resource: Record<string, unknown>): string {
	return `{"resourceSpans":[{"resource":{"attributes":${JSON.stringify(pairs(resource))}},"scopeSpans":[{"spans":[${spans.join(',')}]}]}]}`;
}
