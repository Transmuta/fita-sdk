/**
 * Fita's sampling: the sampled fraction (`sampleRate`) and the whole trace of every request with an error, always
 * (https://fita.sh/docs/sdk, "Configuration").
 *
 * Sampling alone would throw the trace away before knowing whether there was an error. So Fita's sampler records
 * every span: a sampled one goes out marked (and the `traceparent` carries the mark), and an unsampled one is only
 * recorded here. The `TraceBuffer` sends the sampled one at once, and holds the spans of an unsampled trace until it
 * ends: if any span had an error, the trace goes whole; if the root span ended without an error, it leaves memory
 * without going.
 *
 * Sampling is by `trace_id` (the last 52 bits), and not by a random number: every service with the same fraction
 * decides alike for the same trace. The mark of an incoming `traceparent` doesn't decide (the browser sends every
 * trace marked).
 *
 * An error is the `ERROR` status, the `error.type` attribute, the `exception` event or a server span with an HTTP
 * status of 500 or above. The first span with an error decides the trace: what was waiting goes out at once.
 *
 * There are caps, so memory doesn't grow: spans per trace, traces waiting, spans held in total and waiting time. Past
 * any of them, the trace decides by what it has seen (and what is waiting hasn't had an error yet: it is left out)
 * and the SDK warns once. With `sampleRate: 1`, everything is sampled and nothing waits. The rule and the caps are
 * the same in every language (docs/new-language.md, in fita-sdk).
 */

import {
	SpanKind,
	SpanStatusCode,
	trace,
	TraceFlags,
	type Attributes,
	type Context,
	type Link
} from '@opentelemetry/api';
import {
	SamplingDecision,
	type ReadableSpan,
	type Sampler,
	type SamplingResult,
	type Span,
	type SpanProcessor
} from '@opentelemetry/sdk-trace';

import { sampled } from '../../shared/src/sampling.ts';

/**
 * Records every span; marks as sampled the trace that falls within the fraction. The child of a span in this process
 * follows its parent; one that comes from outside (the `traceparent`) is sampled here.
 */
export class FitaSampler implements Sampler {
	private readonly rate: () => number;

	constructor(rate: () => number) {
		this.rate = rate;
	}

	shouldSample(
		context: Context,
		traceId: string,
		_name?: string,
		_kind?: SpanKind,
		_attributes?: Attributes,
		_links?: Link[]
	): SamplingResult {
		const parent = trace.getSpanContext(context);
		const keep =
			parent && !parent.isRemote && trace.isSpanContextValid(parent)
				? (parent.traceFlags & TraceFlags.SAMPLED) !== 0
				: sampled(traceId, this.rate());
		return {
			decision: keep ? SamplingDecision.RECORD_AND_SAMPLED : SamplingDecision.RECORD
		};
	}

	toString(): string {
		return 'FitaSampler';
	}
}

export type BufferLimits = {
	/** Spans held for one trace: 1,000. */
	maxSpansPerTrace: number;
	/** Traces waiting to end: 1,000. */
	maxTraces: number;
	/** Spans held in total, for all the traces waiting: 50,000. */
	maxHeldSpans: number;
	/** How long a trace waits for its root span, in ms: 60 s. */
	maxWaitMs: number;
};

const LIMITS: BufferLimits = {
	maxSpansPerTrace: 1000,
	maxTraces: 1000,
	maxHeldSpans: 50_000,
	maxWaitMs: 60_000
};
const MAX_DECIDED = 10_000;

// `root`: the first span of the trace in this process (the entry), whose end closes the wait
type Waiting = { spans: ReadableSpan[]; since: number; root: string | undefined };

/** Was the span sampled? */
const isSampled = (span: ReadableSpan) =>
	(span.spanContext().traceFlags & TraceFlags.SAMPLED) !== 0;

/** The span had an error: the status, `error.type`, the `exception` event or a 5xx from the server. */
export function isError(span: ReadableSpan): boolean {
	if (span.status.code === SpanStatusCode.ERROR) return true;
	const attributes = span.attributes;
	if (attributes['error.type'] !== undefined) return true;
	if (span.events.some((event) => event.name === 'exception')) return true;
	if (span.kind !== SpanKind.SERVER) return false;
	const status = Number(attributes['http.response.status_code'] ?? attributes['http.status_code']);
	return status >= 500;
}

/** Is the span the entry to this process: without a parent, or with a parent from outside (the `traceparent`)? */
export const isLocalRoot = (span: {
	parentSpanContext?: { isRemote?: boolean } | undefined;
}): boolean => !span.parentSpanContext || span.parentSpanContext.isRemote === true;

/** An unsampled span, marked as sampled: that is what OpenTelemetry's batch accepts to send. */
function asSampled(span: ReadableSpan): ReadableSpan {
	const context = span.spanContext();
	const marked = { ...context, traceFlags: context.traceFlags | TraceFlags.SAMPLED };
	return new Proxy(span, {
		get(target, property) {
			if (property === 'spanContext') return () => marked;
			const value: unknown = Reflect.get(target, property, target);
			return typeof value === 'function'
				? (value as (...a: unknown[]) => unknown).bind(target)
				: value;
		}
	});
}

/** Holds the spans of an unsampled trace until it is known whether there was an error. Never throws. */
export class TraceBuffer implements SpanProcessor {
	private readonly next: SpanProcessor;
	private readonly limits: BufferLimits;
	private readonly warn: (topic: string, message: string) => void;
	private readonly waiting = new Map<string, Waiting>();
	private readonly decided = new Map<string, boolean>();
	private held = 0;
	private readonly sweep: ReturnType<typeof setInterval>;

	constructor(
		next: SpanProcessor,
		warn: (topic: string, message: string) => void,
		limits: Partial<BufferLimits> = {}
	) {
		this.next = next;
		this.warn = warn;
		this.limits = { ...LIMITS, ...limits };
		this.sweep = setInterval(() => this.expire(), Math.min(5000, this.limits.maxWaitMs));
		this.sweep.unref?.();
	}

	/** How many traces are waiting (for the tests). */
	get size(): number {
		return this.waiting.size;
	}

	onStart(span: Span, context: Context): void {
		try {
			if (!isSampled(span) && isLocalRoot(span)) {
				const traceId = span.spanContext().traceId;
				if (!this.decided.has(traceId) && !this.waiting.has(traceId))
					this.wait(traceId, span.spanContext().spanId);
			}
		} catch {
			// carry on
		}
		this.next.onStart(span, context);
	}

	private wait(traceId: string, root: string | undefined): Waiting {
		const entry: Waiting = { spans: [], since: Date.now(), root };
		this.waiting.set(traceId, entry);
		if (this.waiting.size > this.limits.maxTraces) {
			const oldest = this.waiting.keys().next().value as string;
			this.decide(oldest, false);
			this.warn(
				'traces:waiting',
				`more than ${this.limits.maxTraces} traces waiting to end: the oldest are left out (they were not sampled).`
			);
		}
		return entry;
	}

	onEnd(span: ReadableSpan): void {
		try {
			if (isSampled(span)) {
				this.next.onEnd(span);
				return;
			}
			const traceId = span.spanContext().traceId;
			const before = this.decided.get(traceId);
			if (before !== undefined) {
				if (before) this.next.onEnd(asSampled(span));
				return;
			}
			const entry = this.waiting.get(traceId) ?? this.wait(traceId, undefined);
			entry.spans.push(span);
			this.held++;
			const ended = entry.root ? span.spanContext().spanId === entry.root : isLocalRoot(span);
			if (isError(span)) this.decide(traceId, true);
			else if (ended) this.decide(traceId, false);
			else if (entry.spans.length > this.limits.maxSpansPerTrace) {
				this.decide(traceId, false);
				this.warn(
					'traces:spans',
					`a trace went over ${this.limits.maxSpansPerTrace} spans before ending: it is left out (it was not sampled).`
				);
			}
			if (this.held > this.limits.maxHeldSpans) {
				while (this.held > this.limits.maxHeldSpans && this.waiting.size > 0)
					this.decide(this.waiting.keys().next().value as string, false);
				this.warn(
					'traces:memory',
					`more than ${this.limits.maxHeldSpans} spans held waiting for traces to end: the oldest traces are left out (they were not sampled).`
				);
			}
		} catch {
			// tracing never takes the app down
		}
	}

	private decide(traceId: string, keep: boolean): void {
		const entry = this.waiting.get(traceId);
		this.waiting.delete(traceId);
		if (entry) this.held -= entry.spans.length;
		this.decided.set(traceId, keep);
		if (this.decided.size > MAX_DECIDED)
			this.decided.delete(this.decided.keys().next().value as string);
		if (keep && entry) for (const span of entry.spans) this.next.onEnd(asSampled(span));
	}

	private expire(): void {
		const limit = Date.now() - this.limits.maxWaitMs;
		let expired = 0;
		for (const [traceId, entry] of this.waiting) {
			if (entry.since > limit) break;
			this.decide(traceId, false);
			expired++;
		}
		if (expired > 0)
			this.warn(
				'traces:timeout',
				`${expired} trace(s) went more than ${this.limits.maxWaitMs / 1000} s without ending: they are left out (they were not sampled).`
			);
	}

	forceFlush(): Promise<void> {
		return this.next.forceFlush();
	}

	async shutdown(): Promise<void> {
		clearInterval(this.sweep);
		this.waiting.clear();
		this.decided.clear();
		this.held = 0;
		await this.next.shutdown();
	}
}
