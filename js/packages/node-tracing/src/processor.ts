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

import { attempt, isError, messageOf } from '../../shared/src/safe.ts';
import { registry, TRACING, type TracingBridge } from '../../shared/src/tracing-link.ts';
import { FitaExporter } from './exporter.ts';
import { isLocalRoot, TraceBuffer } from './sampling.ts';
import { warn } from './sink.ts';

const MAX_ROOTS = 10_000;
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
		flush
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
			roots.start(span);
			batch.onStart(span, parent);
		},
		onEnd(span) {
			roots.end(span);
			batch.onEnd(span);
		},
		forceFlush: () => batch.forceFlush(),
		async shutdown() {
			await batch.shutdown().catch(() => {});
			roots.clear();
			// gives back the previous link (the processor the app set up, if this one was an extra)
			if (registry[TRACING] === bridge) {
				if (previous) registry[TRACING] = previous;
				else delete registry[TRACING];
			}
		}
	};
}
