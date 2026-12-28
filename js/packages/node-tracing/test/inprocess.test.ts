// Tracing without another process: what comes out of the exporter and of the link with the main package when
// something around them fails. The whole path, with `--import` and the libraries, is in tracing.test.ts.
import { context, propagation, SpanKind, SpanStatusCode, trace } from '@opentelemetry/api';
import type { Instrumentation } from '@opentelemetry/instrumentation';
import type { ReadableSpan, SpanProcessor } from '@opentelemetry/sdk-trace';
import { afterEach, beforeEach, describe, expect, test, vi } from 'vitest';

import { makePolicy, redact } from '../../shared/src/redact.ts';
import { registry, SINK, TRACING, type SpanSink } from '../../shared/src/tracing-link.ts';
import { FitaExporter } from '../src/exporter.ts';
import {
	fitaSpanProcessor,
	installedInstrumentations,
	instrumentedModules,
	KNOWN_INSTRUMENTATIONS,
	startTracing,
	type Tracing
} from '../src/index.ts';
import { TraceBuffer } from '../src/sampling.ts';
import { sampleRate, warn } from '../src/sink.ts';

type Sent = {
	resource: { attributes: { key: string }[] };
	scopeSpans: { scope: { name: string }; spans: Record<string, unknown>[] }[];
};
let sent: Sent[];
let warnings: string[];
let tracing: Tracing | undefined;

function publishSink(o: Partial<SpanSink> = {}): void {
	registry[SINK] = {
		sendSpans: (spans) => void sent.push(spans as Sent),
		clean: (attributes) => attributes,
		resource: () => ({ service: 'shop', env: 'production', release: 'v1' }),
		sampleRate: () => undefined,
		warn: (_topic, message) => warnings.push(message),
		...o
	};
}
const spansSent = () => sent.flatMap((s) => s.scopeSpans.flatMap((scope) => scope.spans));
const tracer = () => trace.getTracer('test', '1.0');

beforeEach(() => {
	sent = [];
	warnings = [];
	vi.stubEnv('FITA_SAMPLE_RATE', undefined);
});
afterEach(async () => {
	await tracing?.shutdown();
	tracing = undefined;
	delete registry[SINK];
	vi.unstubAllEnvs();
	vi.restoreAllMocks();
});

test('the password of an object that became text does not go out in the name, the status, the event or the attribute', async () => {
	publishSink({ clean: (a) => redact(a, makePolicy()) as Record<string, unknown> });
	tracing = startTracing({ instrumentations: [] });
	const json = '{"password":"must-not-leak"}';
	const span = tracer().startSpan(`POST ${json}`, { attributes: { body: json } });
	span.addEvent(json, { body: json });
	span.setStatus({ code: 2, message: json });
	span.recordException(new Error(json));
	span.end();
	await registry[TRACING]!.flush!();
	const all = JSON.stringify(spansSent());
	expect(all).not.toContain('must-not-leak');
	expect(all.split('[redacted]').length).toBeGreaterThanOrEqual(7);
});

test('the values in the query of a database span do not go out, in its name either', async () => {
	publishSink({
		clean: (a) => redact(a, makePolicy({ patterns: false })) as Record<string, unknown>
	});
	tracing = startTracing({ instrumentations: [] });
	const query = "select\n'ana@example.com', 7 from `users`";
	tracer()
		.startSpan("select\n'ana@example.com',", {
			kind: SpanKind.CLIENT,
			attributes: { 'db.system': 'mysql', 'db.statement': query, 'net.peer.name': 'db' }
		})
		.end();
	// a value past the cut of a long text, which would lose the quote that closes it
	tracer()
		.startSpan('SELECT', {
			attributes: { 'db.query.text': `select '${'ana '.repeat(20_000)}', name` }
		})
		.end();
	await registry[TRACING]!.flush!();
	const [short, long] = spansSent() as { name: string; attributes: unknown }[];
	expect(short!.name).toBe('select\n?,');
	expect(short!.attributes).toContainEqual({
		key: 'db.statement',
		value: { stringValue: 'select\n?, ? from `users`' }
	});
	expect(long!.attributes).toEqual([
		{ key: 'db.query.text', value: { stringValue: 'select ?, name' } }
	]);
});

describe('the span linked to the main package', () => {
	beforeEach(() => {
		publishSink();
		tracing = startTracing({ instrumentations: [] });
	});

	test("the user and the flag go on the current span and on the request's, and go out with the service", async () => {
		tracer().startActiveSpan('GET /order', { kind: SpanKind.SERVER }, (root) => {
			tracer().startActiveSpan('charge', (child) => {
				registry[TRACING]!.onUser('u1');
				registry[TRACING]!.onFlag('checkout', 'new');
				child.end();
			});
			root.end();
		});
		await registry[TRACING]!.flush!();
		const spans = spansSent();
		expect(spans.map((s) => s['name'])).toEqual(['charge', 'GET /order']);
		for (const span of spans)
			expect(span['attributes']).toEqual(
				expect.arrayContaining([
					{ key: 'enduser.id', value: { stringValue: 'u1' } },
					{ key: 'flag.checkout', value: { stringValue: 'new' } }
				])
			);
		expect(spans[0]!['parentSpanId']).toBe(spans[1]!['spanId']);
		expect(sent[0]!.resource.attributes.map((a) => a.key)).toContain('service.version');
	});

	test('outside a span, nothing to note and nothing to refer to', () => {
		const bridge = registry[TRACING]!;
		expect(bridge.current()).toBeUndefined();
		expect(() => {
			bridge.onUser('u1');
			bridge.onFlag('a', 'b');
			bridge.onError(new Error('x'));
		}).not.toThrow();
	});

	test.each<[string, () => unknown, string]>([
		['an error', () => new Error('gateway down'), 'gateway down'],
		['a text', () => 'gateway down', 'gateway down'],
		['what does not become text', () => Object.create(null) as unknown, '[unreadable]'],
		[
			'an error that throws when read',
			() =>
				Object.defineProperty(new Error(), 'message', {
					get() {
						throw new Error('unreadable');
					}
				}),
			'[unreadable]'
		]
	])('%s marks the span with an error, and the span closes', async (_name, make, message) => {
		tracer().startActiveSpan('charge', (span) => {
			registry[TRACING]!.onError(make());
			span.end();
		});
		await registry[TRACING]!.flush!();
		expect(spansSent()[0]!['status']).toEqual({ code: SpanStatusCode.ERROR, message });
	});

	test('a query that only runs when awaited runs inside its span, which measures it and gets its failure', async () => {
		const lazy = (run: () => Promise<unknown>) =>
			({
				then: (ok?: (v: unknown) => unknown, ko?: (e: unknown) => unknown) => run().then(ok, ko)
			}) as PromiseLike<unknown>;
		const wait = () => new Promise((resolve) => setTimeout(resolve, 30));
		const bridge = registry[TRACING]!;
		let inside: unknown;
		const rows = await bridge.span!('query', () =>
			lazy(async () => {
				inside = bridge.current()?.spanId;
				await wait();
				return ['row'];
			})
		);
		expect(rows).toEqual(['row']);
		const broken = bridge.span!('broken', () => lazy(() => Promise.reject(new Error('no table'))));
		await expect(broken).rejects.toThrow('no table');
		// one nobody awaits doesn't take the process down
		void bridge.span!('left', () => lazy(() => Promise.reject(new Error('left'))));
		await wait();
		await bridge.flush!();
		const [query, failed] = spansSent();
		expect(query!['spanId']).toBe(inside);
		const ms =
			Number(
				BigInt(query!['endTimeUnixNano'] as string) - BigInt(query!['startTimeUnixNano'] as string)
			) / 1e6;
		expect(ms).toBeGreaterThanOrEqual(25);
		expect(failed!['status']).toEqual({ code: SpanStatusCode.ERROR, message: 'no table' });
	});

	test('the traceparent of a call goes only to a target; that of a job in a queue always goes', () => {
		publishSink({ propagationTargets: () => ['api.example.com'] });
		const header = (kind: SpanKind, attributes: Record<string, string>) => {
			const span = tracer().startSpan('x', { kind, attributes });
			const carrier: Record<string, string> = {};
			propagation.inject(trace.setSpan(context.active(), span), carrier);
			span.end();
			return carrier['traceparent'];
		};
		expect(header(SpanKind.CLIENT, { 'url.full': 'https://api.example.com/x' })).toBeDefined();
		expect(header(SpanKind.CLIENT, { 'http.url': 'https://api.example.com/x' })).toBeDefined();
		expect(header(SpanKind.CLIENT, { 'url.full': 'https://other.site/x' })).toBeUndefined();
		expect(header(SpanKind.CLIENT, { 'http.request.method': 'GET' })).toBeUndefined();
		expect(header(SpanKind.PRODUCER, { 'messaging.system': 'bullmq' })).toBeDefined();
		// before `fita.init`, or with a main package from before the option, nowhere
		publishSink();
		expect(header(SpanKind.CLIENT, { 'url.full': 'https://api.example.com/x' })).toBeUndefined();
	});

	test("the SDK's own request does not become a span", async () => {
		registry[TRACING]!.suppress(() => tracer().startSpan('POST /v1/logs').end());
		await registry[TRACING]!.flush!();
		expect(spansSent()).toEqual([]);
	});

	test('turning it on again returns the one already on', () => {
		expect(startTracing()).toBe(tracing);
	});

	test('fita.span: a child of the active span, with its attributes, closed when the function ends', async () => {
		const bridge = registry[TRACING]!;
		tracer().startActiveSpan('GET /order', { kind: SpanKind.SERVER }, (root) => {
			expect(bridge.span!('charge', () => 'paid', { 'order.id': 7 })).toBe('paid');
			root.end();
		});
		await registry[TRACING]!.flush!();
		const [charge, root] = spansSent();
		expect(charge!['name']).toBe('charge');
		expect(charge!['parentSpanId']).toBe(root!['spanId']);
		expect(charge!['attributes']).toEqual(
			expect.arrayContaining([{ key: 'order.id', value: { intValue: '7' } }])
		);
	});

	test('fita.span: async, the span closes when the promise does, and an error marks it and goes on', async () => {
		const bridge = registry[TRACING]!;
		const later = bridge.span!('slow', async () => {
			await new Promise((resolve) => setTimeout(resolve, 20));
			return 'done';
		});
		await expect(later).resolves.toBe('done');
		await expect(
			bridge.span!('broken', async () => {
				throw new Error('gateway down');
			})
		).rejects.toThrow('gateway down');
		expect(() =>
			bridge.span!('sync broken', () => {
				throw new Error('declined');
			})
		).toThrow('declined');
		await registry[TRACING]!.flush!();
		const byName = Object.fromEntries(spansSent().map((s) => [s['name'], s]));
		const slow = byName['slow']!;
		const ms =
			(Number(BigInt(slow['endTimeUnixNano'] as string)) -
				Number(BigInt(slow['startTimeUnixNano'] as string))) /
			1e6;
		expect(ms).toBeGreaterThanOrEqual(15);
		expect(byName['broken']!['status']).toEqual({
			code: SpanStatusCode.ERROR,
			message: 'gateway down'
		});
		expect(byName['sync broken']!['status']).toEqual({
			code: SpanStatusCode.ERROR,
			message: 'declined'
		});
	});
});

describe('an instrumentation that breaks', () => {
	test('the ESM hook gets the modules the instrumentations patch; one without the list, or whose list throws, adds none', () => {
		publishSink();
		const odd = (name: string, getModuleDefinitions: () => unknown) =>
			({
				instrumentationName: name,
				setTracerProvider() {},
				setMeterProvider() {},
				getConfig: () => ({ enabled: true }),
				enable() {},
				disable() {},
				getModuleDefinitions
			}) as unknown as Instrumentation;
		tracing = startTracing({
			instrumentations: [
				odd('throws', () => {
					throw new Error('defect');
				}),
				odd('nameless', () => [{ name: 42 }, { name: 'shop-lib' }])
			]
		});
		expect(instrumentedModules()).toEqual(expect.arrayContaining(['http', 'https', 'shop-lib']));
		expect(instrumentedModules()).not.toContain(42);
	});

	test('when turning on is left out with a warning, and tracing turns on with the rest', async () => {
		publishSink();
		const broken = {
			instrumentationName: 'broken',
			setTracerProvider() {
				throw new Error('defect');
			}
		} as unknown as Instrumentation;
		tracing = startTracing({ instrumentations: [broken, null as unknown as Instrumentation] });
		expect(warnings.join()).toContain(
			'the instrumentation broken did not turn on, and is left out: defect'
		);
		tracer().startSpan('carries on').end();
		await registry[TRACING]!.flush!();
		expect(spansSent()).toHaveLength(1);
	});

	test('one that is not installed, one that does not export the class and one that does not load', () => {
		publishSink();
		expect(
			installedInstrumentations([
				['package-that-does-not-exist', 'X'],
				['node:path', 'NotThere'],
				// the class exists, and its constructor throws without the arguments
				['node:fs', 'ReadStream'],
				// the file exists and isn't a module
				['@opentelemetry/api/package.json', 'X']
			])
		).toEqual([]);
		expect(warnings).toHaveLength(1);
		expect(warnings[0]).toContain('the instrumentation node:fs did not turn on');
		const express = installedInstrumentations(KNOWN_INSTRUMENTATIONS.slice(0, 1));
		expect(express.map((i) => i.instrumentationName)).toEqual([
			'@opentelemetry/instrumentation-express'
		]);
	});
});

describe('the exporter', () => {
	const span = (name: string, o: object = {}) =>
		({
			name,
			kind: SpanKind.INTERNAL,
			spanContext: () => ({ traceId: 'a'.repeat(32), spanId: 'b'.repeat(16), traceFlags: 1 }),
			startTime: [1, 0],
			endTime: [2, 5],
			status: { code: 0 },
			attributes: {
				text: 'a',
				truth: true,
				integer: 7,
				fraction: 0.5,
				list: ['a', {}],
				nothing: null
			},
			events: [],
			instrumentationScope: { name: 'test' },
			...o
		}) as unknown as ReadableSpan;

	test('before fita.init it keeps up to 2,000, the newest, and then delivers them', () => {
		const exporter = new FitaExporter();
		const done = vi.fn();
		exporter.export(
			Array.from({ length: 2100 }, (_, i) => span(`${i}`)),
			done
		);
		publishSink();
		exporter.export([span('new')], done);
		const names = spansSent().map((s) => s['name']);
		expect([names.length, names[0], names.at(-1)]).toEqual([2001, '100', 'new']);
		exporter.export([span('other')], done);
		expect(spansSent()).toHaveLength(2002);
		expect(done.mock.calls).toEqual([[{ code: 0 }], [{ code: 0 }], [{ code: 0 }]]);
	});

	test('a span that cannot be converted is left out, and the others in the batch go', () => {
		publishSink();
		new FitaExporter().export([span('good'), span('no time', { startTime: [NaN, 0] })], () => {});
		expect(spansSent().map((s) => s['name'])).toEqual(['good']);
		expect(spansSent()[0]!['attributes']).toEqual([
			{ key: 'text', value: { stringValue: 'a' } },
			{ key: 'truth', value: { boolValue: true } },
			{ key: 'integer', value: { intValue: '7' } },
			{ key: 'fraction', value: { doubleValue: 0.5 } },
			{ key: 'list', value: { arrayValue: { values: [{ stringValue: 'a' }] } } }
		]);
	});

	test('a main package that breaks takes nothing down, and the next batch goes', () => {
		publishSink({
			resource: () => {
				throw new Error('defect');
			}
		});
		const exporter = new FitaExporter();
		const done = vi.fn();
		exporter.export([span('lost')], done);
		publishSink();
		exporter.export([span('next')], done);
		expect(done).toHaveBeenCalledTimes(2);
		expect(spansSent().map((s) => s['name'])).toEqual(['next']);
	});
});

test('a defect in the next processor does not reach the app, nor leaves the trace stuck', () => {
	const next = {
		onStart() {},
		onEnd() {
			throw new Error('defect');
		},
		forceFlush: () => Promise.resolve(),
		shutdown: () => Promise.resolve()
	} as unknown as SpanProcessor;
	const buffer = new TraceBuffer(next, () => {});
	const span = {
		spanContext: () => ({ traceId: 't', spanId: 'r', traceFlags: 0 }),
		status: { code: SpanStatusCode.ERROR },
		attributes: {},
		events: []
	} as unknown as ReadableSpan & Parameters<SpanProcessor['onStart']>[0];
	expect(() => {
		buffer.onStart(span, {} as never);
		buffer.onEnd(span);
	}).not.toThrow();
	expect(buffer.size).toBe(0);
});

test('an extra processor gives back, when turned off, the link that was there before', async () => {
	const first = fitaSpanProcessor();
	const bridge = registry[TRACING];
	const second = fitaSpanProcessor();
	expect(registry[TRACING]).not.toBe(bridge);
	await second.forceFlush();
	await second.shutdown();
	expect(registry[TRACING]).toBe(bridge);
	await first.shutdown();
	expect(registry[TRACING]).toBeUndefined();
});

describe('the sampled fraction', () => {
	test('FITA_SAMPLE_RATE, then init, then the option, and 1 with none', () => {
		expect(sampleRate(undefined)).toBe(1);
		expect(sampleRate(0.3)).toBe(0.3);
		publishSink({ sampleRate: () => 0.2 });
		expect(sampleRate(0.3)).toBe(0.2);
		vi.stubEnv('FITA_SAMPLE_RATE', '0.1');
		expect(sampleRate(0.3)).toBe(0.1);
	});

	test('a main package of another version, without the function or with it broken, does not get in the way', () => {
		publishSink({
			sampleRate: () => {
				throw new Error('defect');
			}
		});
		expect(sampleRate(0.3)).toBe(0.3);
		delete registry[SINK]!.sampleRate;
		expect(sampleRate(0.3)).toBe(0.3);
	});
});

test('before init, the warning goes to stderr, once a minute per topic', () => {
	const write = vi.spyOn(process.stderr, 'write').mockReturnValue(true);
	warn('a-topic', 'wait');
	warn('a-topic', 'wait');
	expect(write.mock.calls).toEqual([['[fita] wait\n']]);
	write.mockImplementation(() => {
		throw new Error('no stderr');
	});
	expect(() => warn('another-topic', 'x')).not.toThrow();
});

describe('the routine nobody is behind', () => {
	const request = (path: string, attribute = 'url.path') => {
		const root = tracer().startSpan('GET', {
			kind: SpanKind.SERVER,
			attributes: { [attribute]: path }
		});
		const ctx = trace.setSpan(context.active(), root);
		const child = tracer().startSpan('SELECT 1', { kind: SpanKind.CLIENT }, ctx);
		child.setStatus({ code: SpanStatusCode.ERROR });
		child.end();
		root.end();
	};
	const paths = () =>
		spansSent()
			.filter((s) => s['kind'] === 2)
			.map(
				(s) =>
					(s['attributes'] as { key: string; value: { stringValue: string } }[]).find((a) =>
						['url.path', 'http.target'].includes(a.key)
					)?.value.stringValue
			);

	test("the probe's trace doesn't go, not even its child with an error; the request's goes", async () => {
		publishSink({ ignoredPaths: () => ['/healthz', '/saude'] });
		tracing = startTracing({ instrumentations: [] });
		request('/healthz');
		request('/saude?x=1', 'http.target');
		request('/orders');
		await registry[TRACING]!.flush!();
		expect(paths()).toEqual(['/orders']);
		expect(spansSent()).toHaveLength(2);
	});

	test('a probe with a traceparent from outside does not hide the later requests of the same trace', async () => {
		publishSink({ ignoredPaths: () => ['/healthz'] });
		tracing = startTracing({ instrumentations: [] });
		const traceId = '4bf92f3577b34da6a3ce929d0e0e4736';
		const from = (spanId: string) =>
			trace.setSpanContext(context.active(), { traceId, spanId, traceFlags: 1, isRemote: true });
		const incoming = (path: string, spanId: string) => {
			const root = tracer().startSpan(
				'GET',
				{ kind: SpanKind.SERVER, attributes: { 'url.path': path } },
				from(spanId)
			);
			const inside = trace.setSpan(context.active(), root);
			const call = tracer().startSpan('GET', { kind: SpanKind.CLIENT }, inside);
			return { root, call };
		};
		const probe = incoming('/healthz', 'aaaaaaaaaaaaaaaa');
		// the call the probe made comes back to this process, continuing the trace: it goes with the probe
		const back = tracer().startSpan(
			'GET',
			{ kind: SpanKind.SERVER, attributes: { 'url.path': '/dependency' } },
			from(probe.call.spanContext().spanId)
		);
		back.end();
		probe.call.end();
		probe.root.end();
		const attack = incoming('/api/transfer', 'bbbbbbbbbbbbbbbb');
		attack.call.setStatus({ code: SpanStatusCode.ERROR });
		attack.call.end();
		attack.root.end();
		await registry[TRACING]!.flush!();
		expect(paths()).toEqual(['/api/transfer']);
		expect(spansSent()).toHaveLength(2);
	});

	test("a GET to a static file or a framework's build doesn't become a trace; `ignoreStaticAssets: false` keeps it", async () => {
		const get = (path: string, method = 'GET') =>
			tracer()
				.startSpan('GET', {
					kind: SpanKind.SERVER,
					attributes: { 'url.path': path, 'http.request.method': method }
				})
				.end();
		publishSink({ ignoredPaths: () => [] });
		tracing = startTracing({ instrumentations: [] });
		get('/_app/immutable/nodes/5.XZ.js');
		get('/favicon.ico');
		get('/upload.png', 'POST');
		get('/orders');
		await registry[TRACING]!.flush!();
		expect(paths()).toEqual(['/upload.png', '/orders']);
		await tracing.shutdown();
		sent = [];
		publishSink({ ignoredPaths: () => [], ignoresStaticAssets: () => false });
		tracing = startTracing({ instrumentations: [] });
		get('/favicon.ico');
		await registry[TRACING]!.flush!();
		expect(paths()).toEqual(['/favicon.ico']);
	});

	test('an empty list (FITA_TRACE_ROUTINE) keeps them', async () => {
		publishSink({ ignoredPaths: () => [] });
		tracing = startTracing({ instrumentations: [] });
		request('/healthz');
		await registry[TRACING]!.flush!();
		expect(paths()).toEqual(['/healthz']);
	});

	test('a main package of an older version (or none yet) ignores the default list', async () => {
		publishSink();
		tracing = startTracing({ instrumentations: [] });
		request('/metrics');
		request('/orders');
		await registry[TRACING]!.flush!();
		expect(paths()).toEqual(['/orders']);
	});

	test('a list that breaks takes nothing down: the trace goes', async () => {
		publishSink({
			ignoredPaths: () => {
				throw new Error('broken');
			}
		});
		tracing = startTracing({ instrumentations: [] });
		request('/orders');
		await registry[TRACING]!.flush!();
		expect(paths()).toEqual(['/orders']);
	});
});
