/**
 * OpenTelemetry's spans in OTLP JSON (`POST /v1/traces`), which Fita reads: the ids in hexadecimal, the times in
 * nanoseconds (as text, because they go past JSON's integer), the span kind in OTLP's numbering (OpenTelemetry JS
 * starts at 0; OTLP, at 1) and the attributes with the type of each value.
 *
 * The attributes, the span name and the event name go through the main package's redaction (`clean`) before becoming
 * OTLP: a `?token=` in a URL, a CPF in an error message, a credential in an attribute with a secret name come out as
 * `[redacted]`, as in the logs. Before that, the values in a database's query become `?` (query-text.ts).
 */

import { SpanKind, type HrTime } from '@opentelemetry/api';
import type { ReadableSpan } from '@opentelemetry/sdk-trace';

import { hideSpanQuery } from '../../shared/src/query-text.ts';
import { attempt } from '../../shared/src/safe.ts';
import { cleanUrl } from '../../shared/src/trail.ts';

export type Clean = (attributes: Record<string, unknown>) => Record<string, unknown>;
type AnyValue =
	| { stringValue: string }
	| { boolValue: boolean }
	| { intValue: string }
	| { doubleValue: number }
	| { arrayValue: { values: AnyValue[] } };

const nanos = ([seconds, ns]: HrTime): string =>
	(BigInt(seconds) * 1_000_000_000n + BigInt(ns)).toString();

function value(v: unknown): AnyValue | undefined {
	if (typeof v === 'string') return { stringValue: v };
	if (typeof v === 'boolean') return { boolValue: v };
	if (typeof v === 'number' && Number.isFinite(v))
		return Number.isInteger(v) ? { intValue: String(v) } : { doubleValue: v };
	if (Array.isArray(v)) {
		const values = v.map(value).filter((x): x is AnyValue => x !== undefined);
		return { arrayValue: { values } };
	}
	return undefined;
}

function attributes(
	input: Record<string, unknown>,
	clean: Clean
): { key: string; value: AnyValue }[] {
	const out: { key: string; value: AnyValue }[] = [];
	for (const [key, raw] of Object.entries(clean(input))) {
		const v = value(raw);
		if (v) out.push({ key, value: v });
	}
	return out;
}

/** A loose text with the same redaction: some instrumentations put the address in the span name. */
function text(value: string, clean: Clean): string {
	const { m } = clean({ m: value });
	return typeof m === 'string' ? m : '';
}

const URLS = ['url.full', 'http.url'];
const PATHS = ['url.path', 'http.target'];

/**
 * The address of a request the app makes, without what can be a secret in its path, as in the breadcrumbs
 * (contract/breadcrumbs.json): a Slack webhook or a Telegram bot has the secret there. The query stays, and goes
 * through the redaction by name. The request the app receives keeps its own path: there the route is the app's.
 */
export function safeAddress(attributes: Record<string, unknown>): Record<string, unknown> {
	const out = { ...attributes };
	let path: string | undefined;
	for (const name of URLS) {
		const raw = out[name];
		if (typeof raw !== 'string') continue;
		const clean = cleanUrl(raw);
		if (!clean) continue;
		const query = raw.split('#')[0]!.indexOf('?');
		out[name] = query < 0 ? clean : clean + raw.split('#')[0]!.slice(query);
		path = attempt(() => decodeURI(new URL(clean).pathname), undefined);
	}
	for (const name of PATHS) {
		const raw = out[name];
		if (typeof raw !== 'string') continue;
		const query = raw.indexOf('?');
		const host = out['server.address'] ?? out['net.peer.name'];
		const own = cleanUrl(`https://${typeof host === 'string' && host ? host : 'x'}${raw}`);
		const safe = path ?? attempt(() => decodeURI(new URL(own).pathname), '/[redacted]');
		out[name] = query < 0 ? safe : safe + raw.slice(query);
	}
	return out;
}

function span(s: ReadableSpan, clean: Clean, fullPaths: boolean): Record<string, unknown> {
	const context = s.spanContext();
	const own = hideSpanQuery(s.name, s.attributes);
	const out: Record<string, unknown> = {
		traceId: context.traceId,
		spanId: context.spanId,
		name: text(own.name, clean),
		kind: s.kind + 1,
		startTimeUnixNano: nanos(s.startTime),
		endTimeUnixNano: nanos(s.endTime),
		attributes: attributes(
			s.kind === SpanKind.CLIENT && !fullPaths ? safeAddress(own.attributes) : own.attributes,
			clean
		),
		events: s.events.map((e) => ({
			timeUnixNano: nanos(e.time),
			name: text(e.name, clean),
			attributes: attributes(e.attributes ?? {}, clean)
		})),
		status: s.status.message
			? { code: s.status.code, message: text(s.status.message, clean) }
			: { code: s.status.code }
	};
	if (s.parentSpanContext?.spanId) out['parentSpanId'] = s.parentSpanContext.spanId;
	return out;
}

/**
 * One `resourceSpans` with the spans, grouped by instrumentation scope. A span that can't be converted (a time that
 * isn't a number, for example) is left out, and the others in the batch go.
 */
export function resourceSpans(
	spans: readonly ReadableSpan[],
	resource: Record<string, unknown>,
	clean: Clean,
	fullPaths = false
): Record<string, unknown> {
	const scopes = new Map<
		string,
		{ scope: { name: string; version?: string }; spans: Record<string, unknown>[] }
	>();
	for (const s of spans) {
		const converted = attempt(() => span(s, clean, fullPaths), undefined);
		if (!converted) continue;
		const { name, version } = s.instrumentationScope;
		const key = `${name}@${version ?? ''}`;
		let entry = scopes.get(key);
		if (!entry) {
			entry = { scope: version ? { name, version } : { name }, spans: [] };
			scopes.set(key, entry);
		}
		entry.spans.push(converted);
	}
	return {
		resource: { attributes: attributes(resource, clean) },
		scopeSpans: [...scopes.values()]
	};
}
