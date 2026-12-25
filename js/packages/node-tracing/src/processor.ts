/**
 * Fita's processor: receives each OpenTelemetry span, sends through `@fita-sh/node` the ones that are in
 * (`sampling.ts`), and registers the link the main package uses to put the user, the variant and the error on the
 * span, and the `trace_id` on the log and the error.
 */

import {
	context,
	SpanKind,
	SpanStatusCode,
	trace,
	type Context,
	type Span
} from '@opentelemetry/api';
import { suppressTracing } from '@opentelemetry/core';
import {
	BatchSpanProcessor,
	type ReadableSpan,
	type Span as SdkSpan,
	type SpanProcessor
} from '@opentelemetry/sdk-trace';

import { DEFAULT_IGNORED_PATHS, isIgnoredPath, isStaticAsset } from '../../shared/src/routine.ts';
import { attempt, isError, messageOf } from '../../shared/src/safe.ts';
import { registry, TRACING, type TracingBridge } from '../../shared/src/tracing-link.ts';
import { FitaExporter } from './exporter.ts';
import { VERSION } from './version.ts';
import { isLocalRoot, TraceBuffer } from './sampling.ts';
import { sink, warn } from './sink.ts';

const MAX_ROOTS = 10_000;
// the spans of routine requests remembered, so their descendants are left out too
const MAX_DROPPED = 50_000;
const EXPORT_MS = 1000;

/** The root span of each trace in this process (the request), to put the flag and the user on it. */
class Roots {
	private readonly spans = new Map<string, Span>();

	of(span: Span): Span | undefined {
		return this.spans.get(span.spanContext().traceId);
	}

	start(span: SdkSpan): void {
		if (!isLocalRoot(span) && span.kind !== SpanKind.SERVER) return;
		const { traceId } = span.spanContext();
		if (this.spans.has(traceId)) return;
		if (this.spans.size >= MAX_ROOTS) this.spans.clear();
		this.spans.set(traceId, span);
	}

	end(span: ReadableSpan): void {
		const { traceId, spanId } = span.spanContext();
		if (this.spans.get(traceId)?.spanContext().spanId === spanId) this.spans.delete(traceId);
	}

	clear(): void {
		this.spans.clear();
	}
}

/**
 * The traces of the routine nobody is behind (contract/routine.json): the request to the health probe or to the metrics
 * scrape, and everything it starts (the database ping, the call to another service, which continues the trace). The
 * decision is taken when the request's span starts, by its path, and follows its descendants by span id: a span whose
 * parent was left out is left out too, sampled or not. Never by the trace id alone: a later request that reuses the
 * same trace id from outside (a `traceparent` anyone can send) is traced as usual. The list comes from `fita.init`;
 * before it (or with an older main package), the default one. A GET to a static file (contract/static-assets.json)
 * is left out the same way.
 */
class Routine {
	private readonly dropped = new Set<string>();

	private static list(): readonly string[] {
		return attempt(() => sink()?.ignoredPaths?.() ?? DEFAULT_IGNORED_PATHS, DEFAULT_IGNORED_PATHS);
	}

	private drop(spanId: string): true {
		if (this.dropped.size >= MAX_DROPPED)
			this.dropped.delete(this.dropped.values().next().value as string);
		this.dropped.add(spanId);
		return true;
	}

	/** Whether the span that starts is routine: the request to a path on the list, or the child of one left out. */
	start(span: SdkSpan): boolean {
		const { spanId } = span.spanContext();
		const parent = span.parentSpanContext?.spanId;
		if (parent && this.dropped.has(parent)) return this.drop(spanId);
		if (span.kind !== SpanKind.SERVER || !isLocalRoot(span)) return false;
		const path = span.attributes['url.path'] ?? span.attributes['http.target'];
		if (isIgnoredPath(path, Routine.list())) return this.drop(spanId);
		const method = span.attributes['http.request.method'] ?? span.attributes['http.method'];
		return Routine.skipsStatic() && isStaticAsset(method, path) && this.drop(spanId);
	}

	/** A GET to a static file is left out too (contract/static-assets.json), unless the app keeps them. */
	private static skipsStatic(): boolean {
		return attempt(() => sink()?.ignoresStaticAssets?.() ?? true, true);
	}

	/** Whether the span that ended was left out when it started. */
	ended(span: ReadableSpan): boolean {
		return this.dropped.has(span.spanContext().spanId);
	}

	clear(): void {
		this.dropped.clear();
	}
}

/**
 * What the main package calls for each flag, user and error. An error in here stops there, and doesn't reach the app.
 */
function createBridge(roots: Roots, flush: () => Promise<void>): TracingBridge {
	const active = () => {
		const span = trace.getActiveSpan();
		return span?.isRecording() ? span : undefined;
	};
	/** On the current span and on the request's: it is what lets Fita compare requests by variant. */
	const annotate = (key: string, value: string) => {
		const span = active();
		span?.setAttribute(key, value);
		if (span) roots.of(span)?.setAttribute(key, value);
	};
	return {
		current() {
			const c = trace.getActiveSpan()?.spanContext();
			return c && trace.isSpanContextValid(c)
				? { traceId: c.traceId, spanId: c.spanId }
				: undefined;
		},
		onFlag: (name, variant) => annotate(`flag.${name}`, variant),
		onUser: (id) => annotate('enduser.id', id),
		onError(error) {
			const span = active();
			if (!span) return;
			// the status first: it is what makes the whole trace go, and an error that can't be read must not prevent
			// that
			span.setStatus({ code: SpanStatusCode.ERROR, message: messageOf(error) });
			if (isError(error)) attempt(() => span.recordException(error), undefined);
		},
		suppress: (fn) => context.with(suppressTracing(context.active()), fn),
		flush,
		span<T>(name: string, fn: () => T, attributes?: Record<string, string | number | boolean>): T {
			const tracer = trace.getTracer('fita-sh.node', VERSION);
			return tracer.startActiveSpan(name, { attributes: attributes ?? {} }, (span) => {
				const failed = (error: unknown) => {
					attempt(() => {
						span.setStatus({ code: SpanStatusCode.ERROR, message: messageOf(error) });
						if (isError(error)) span.recordException(error);
						span.end();
					}, undefined);
				};
				let result: T;
				try {
					result = fn();
				} catch (error) {
					failed(error);
					throw error;
				}
				if (attempt(() => result instanceof Promise, false))
					return (result as Promise<unknown>).then(
						(value) => {
							span.end();
							return value;
						},
						(error: unknown) => {
							failed(error);
							throw error;
						}
					) as T;
				span.end();
				return result;
			});
		}
	};
}

/**
 * Fita's processor, for an app that already sets up its own OpenTelemetry:
 *
 *   new NodeSDK({ spanProcessors: [fitaSpanProcessor()] })
 *
 * It sends the spans through the queue, the key and the redaction of `@fita-sh/node`, and links flags, users, logs
 * and errors to the trace. In that case, sampling is the app's.
 */
export function fitaSpanProcessor(): SpanProcessor {
	const roots = new Roots();
	const routine = new Routine();
	const batch = new TraceBuffer(
		new BatchSpanProcessor({
			exporter: new FitaExporter(),
			scheduledDelayMillis: EXPORT_MS
		}),
		warn
	);
	const bridge = createBridge(roots, () => batch.forceFlush());
	const previous = registry[TRACING];
	registry[TRACING] = bridge;

	return {
		onStart(span, parent: Context) {
			if (attempt(() => routine.start(span), false)) return;
			roots.start(span);
			batch.onStart(span, parent);
		},
		onEnd(span) {
			if (attempt(() => routine.ended(span), false)) return;
			roots.end(span);
			batch.onEnd(span);
		},
		forceFlush: () => batch.forceFlush(),
		async shutdown() {
			await batch.shutdown().catch(() => {});
			roots.clear();
			routine.clear();
			// gives back the previous link (the processor the app set up, if this one was an extra)
			if (registry[TRACING] === bridge) {
				if (previous) registry[TRACING] = previous;
				else delete registry[TRACING];
			}
		}
	};
}
