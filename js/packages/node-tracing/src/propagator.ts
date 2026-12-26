/**
 * The `traceparent` in the app's outgoing calls: only to the addresses the app named (`tracePropagationTargets`, in
 * `fita.init`), and to none before it. OpenTelemetry's own propagator sends it to every address, and the trace's id
 * would go to every company the app calls. What isn't an HTTP call keeps it: a job in the app's own queue continues
 * the trace of the request that queued it.
 */

import { SpanKind, trace, type Context, type TextMapSetter } from '@opentelemetry/api';
import { W3CTraceContextPropagator } from '@opentelemetry/core';

import { attempt } from '../../shared/src/safe.ts';
import { isTarget } from '../../shared/src/targets.ts';
import { sink } from './sink.ts';

/** What the SDK's span has besides OpenTelemetry's public type. */
type Readable = { kind?: SpanKind; attributes?: Record<string, unknown> };

/** Whether the span in `context` is an HTTP call to an address that doesn't get the header. */
function isOutside(context: Context): boolean {
	const { kind, attributes = {} } = (trace.getSpan(context) ?? {}) as Readable;
	if (kind !== SpanKind.CLIENT) return false;
	const url = attributes['url.full'] ?? attributes['http.url'];
	const isHttp =
		url !== undefined ||
		attributes['http.request.method'] !== undefined ||
		attributes['http.method'] !== undefined;
	return isHttp && !isTarget(url, sink()?.propagationTargets?.() ?? []);
}

export class FitaPropagator extends W3CTraceContextPropagator {
	override inject(context: Context, carrier: unknown, setter: TextMapSetter): void {
		if (attempt(() => isOutside(context), true)) return;
		super.inject(context, carrier, setter);
	}
}
