// Sampling without a process: sampling by trace_id, waiting for the end of the trace and the caps.
import { readFileSync } from 'node:fs';

import { ROOT_CONTEXT, SpanKind, trace, TraceFlags } from '@opentelemetry/api';
import {
	SamplingDecision,
	type ReadableSpan,
	type Span,
	type SpanProcessor
} from '@opentelemetry/sdk-trace';
import { describe, expect, test } from 'vitest';

import { sampled } from '../../shared/src/sampling.ts';
import { FitaSampler, isError, TraceBuffer } from '../src/sampling.ts';

type Fake = {
	id: string;
	trace: string;
	parent?: string;
	error?: boolean;
	sampled?: boolean;
	kind?: SpanKind;
	attributes?: Record<string, unknown>;
	events?: string[];
};

function span(f: Fake): ReadableSpan & Span {
	return {
		spanContext: () => ({ traceId: f.trace, spanId: f.id, traceFlags: f.sampled ? 1 : 0 }),
		parentSpanContext: f.parent
			? { traceId: f.trace, spanId: f.parent, traceFlags: 0, isRemote: false }
			: undefined,
		status: { code: f.error ? 2 : 0 },
		kind: f.kind ?? SpanKind.INTERNAL,
		attributes: f.attributes ?? {},
		events: (f.events ?? []).map((name) => ({ name, time: [0, 0] }))
	} as unknown as ReadableSpan & Span;
}

type Contract = { cases: { trace_id: string; rate: number; expected: boolean }[] };
const contract = JSON.parse(
	readFileSync(new URL('../../../../contract/traces.json', import.meta.url), 'utf8')
) as Contract;

function buffer(limits = {}) {
	const sent: string[] = [];
	const warnings: string[] = [];
	const next = {
		onStart() {},
		onEnd(s: ReadableSpan) {
			expect(s.spanContext().traceFlags & 1).toBe(1);
			sent.push(s.spanContext().spanId);
		},
		forceFlush: () => Promise.resolve(),
		shutdown: () => Promise.resolve()
	} as unknown as SpanProcessor;
	const b = new TraceBuffer(next, (_topic, message) => warnings.push(message), limits);
	const run = (...spans: Fake[]) => {
		for (const f of spans) b.onStart(span(f), {} as never);
		for (const f of [...spans].reverse()) b.onEnd(span(f));
	};
	return { b, sent, warnings, run };
}

describe('sampling', () => {
	test.each(contract.cases)('the contract: $trace_id with $rate', (c) => {
		expect(sampled(c.trace_id, c.rate)).toBe(c.expected);
	});

	test('the mark of an incoming traceparent does not decide; that of a parent in the same process does', () => {
		const sampler = new FitaSampler(() => 0);
		const parent = (isRemote: boolean) =>
			trace.setSpanContext(ROOT_CONTEXT, {
				traceId: 'ffffffffffffffffffff000000000000',
				spanId: '00f067aa0ba902b7',
				traceFlags: TraceFlags.SAMPLED,
				isRemote
			});
		const id = 'ffffffffffffffffffff000000000000';
		expect(sampler.shouldSample(parent(true), id).decision).toBe(SamplingDecision.RECORD);
		expect(sampler.shouldSample(parent(false), id).decision).toBe(
			SamplingDecision.RECORD_AND_SAMPLED
		);
		expect(new FitaSampler(() => 1).shouldSample(parent(true), id).decision).toBe(
			SamplingDecision.RECORD_AND_SAMPLED
		);
	});

	test('by trace_id: the same trace decides alike, and the fraction matches', () => {
		const id = (n: number) => n.toString(16).padStart(32, '0');
		expect(sampled(id(1), 0)).toBe(false);
		expect(sampled(id(1), 1)).toBe(true);
		let kept = 0;
		for (let i = 0; i < 10_000; i++) {
			const traceId = (BigInt(i) * 0x9e3779b97f4a7c15n).toString(16).padStart(32, '0').slice(-32);
			if (sampled(traceId, 0.1)) kept++;
			expect(sampled(traceId, 0.1)).toBe(sampled(traceId, 0.1));
		}
		expect(kept).toBeGreaterThan(800);
		expect(kept).toBeLessThan(1200);
	});
});

describe('what counts as an error', () => {
	test('the status, error.type, the exception event and a 5xx from the server', () => {
		const base = { id: 's', trace: 't' };
		expect(isError(span({ ...base, error: true }))).toBe(true);
		expect(isError(span({ ...base, attributes: { 'error.type': 'TimeoutError' } }))).toBe(true);
		expect(isError(span({ ...base, events: ['exception'] }))).toBe(true);
		const server = { ...base, kind: SpanKind.SERVER };
		expect(isError(span({ ...server, attributes: { 'http.response.status_code': 502 } }))).toBe(
			true
		);
		expect(isError(span({ ...server, attributes: { 'http.status_code': 500 } }))).toBe(true);
		expect(isError(span({ ...server, attributes: { 'http.response.status_code': 404 } }))).toBe(
			false
		);
		// a 5xx the app got from another service isn't an error in the app
		const client = { ...base, kind: SpanKind.CLIENT };
		expect(isError(span({ ...client, attributes: { 'http.response.status_code': 503 } }))).toBe(
			false
		);
		expect(isError(span({ ...base, events: ['log'] }))).toBe(false);
	});
});

describe('an unsampled trace waits for its end', () => {
	test('with an error in any span, it goes whole; without an error, it does not go', () => {
		const { b, sent, run } = buffer();
		run({ id: 'r1', trace: 't1' }, { id: 'c1', trace: 't1', parent: 'r1', error: true });
		run({ id: 'r2', trace: 't2' }, { id: 'c2', trace: 't2', parent: 'r2' });
		expect(sent.sort()).toEqual(['c1', 'r1']);
		expect(b.size).toBe(0);
	});

	test('a sampled one goes at once, without waiting', () => {
		const { sent, b } = buffer();
		b.onEnd(span({ id: 'c', trace: 't', parent: 'r', sampled: true }));
		expect(sent).toEqual(['c']);
	});

	test('a span that ends after the error goes too', () => {
		const { b, sent } = buffer();
		b.onStart(span({ id: 'r', trace: 't' }), {} as never);
		b.onEnd(span({ id: 'a', trace: 't', parent: 'r' }));
		b.onEnd(span({ id: 'e', trace: 't', parent: 'r', error: true }));
		expect(sent).toEqual(['a', 'e']);
		b.onEnd(span({ id: 'r', trace: 't' }));
		expect(sent).toEqual(['a', 'e', 'r']);
	});

	test('cap on spans per trace: decides by sampling (it is left out) and warns', () => {
		const { b, sent, warnings } = buffer({ maxSpansPerTrace: 2 });
		b.onStart(span({ id: 'r', trace: 't' }), {} as never);
		for (const id of ['a', 'b', 'c']) b.onEnd(span({ id, trace: 't', parent: 'r' }));
		expect(b.size).toBe(0);
		b.onEnd(span({ id: 'd', trace: 't', parent: 'r', error: true }));
		expect(sent).toEqual([]);
		expect(warnings.join()).toContain('went over 2 spans');
	});

	test('cap on traces waiting: the oldest leaves, with a warning', () => {
		const { b, warnings } = buffer({ maxTraces: 2 });
		for (const t of ['t1', 't2', 't3']) b.onStart(span({ id: `r${t}`, trace: t }), {} as never);
		expect(b.size).toBe(2);
		expect(warnings.join()).toContain('more than 2 traces waiting');
	});

	test('cap on spans held in total: the oldest traces leave, with a warning', () => {
		const { b, sent, warnings } = buffer({ maxHeldSpans: 3 });
		for (const t of ['t1', 't2']) b.onStart(span({ id: `r${t}`, trace: t }), {} as never);
		b.onEnd(span({ id: 'a', trace: 't1', parent: 'rt1' }));
		b.onEnd(span({ id: 'b', trace: 't1', parent: 'rt1' }));
		b.onEnd(span({ id: 'c', trace: 't2', parent: 'rt2' }));
		expect(b.size).toBe(2);
		b.onEnd(span({ id: 'd', trace: 't2', parent: 'rt2' }));
		expect(b.size).toBe(1);
		expect(warnings.join()).toContain('more than 3 spans held');
		b.onEnd(span({ id: 'e', trace: 't2', parent: 'rt2', error: true }));
		expect(sent.sort()).toEqual(['c', 'd', 'e']);
	});

	test('waiting time: a trace that does not end leaves, with a warning', async () => {
		const { b, warnings } = buffer({ maxWaitMs: 20 });
		b.onStart(span({ id: 'r', trace: 't' }), {} as never);
		await new Promise((r) => setTimeout(r, 120));
		expect(b.size).toBe(0);
		expect(warnings.join()).toContain('without ending');
		await b.shutdown();
	});
});
