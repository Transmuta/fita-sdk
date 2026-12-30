// The device's traces, from what happens in the app to the request Fita receives (contract/device_spans.json), with a
// fake native module, clock and network. React Native's own `fetch`, which makes an XMLHttpRequest inside, is imitated
// here: it is what makes one request be seen twice.
import { readFileSync } from 'node:fs';
import { afterEach, beforeEach, describe, expect, test, vi } from 'vitest';

import type { Device } from '../src/device.ts';
import { readRate } from '../src/settings.ts';
import { otlpBody, spanOf, toOtlp, Tracer, type Happened, type Span } from '../src/traces.ts';
import type { Fita, NavigationRef, Options } from '../src/types.ts';
import { cleanAddress, screenTemplate } from '../src/urls.ts';
import type { Visit } from '../src/visit.ts';
import { boom, HOST, Phone, PUB, type Body } from './helpers.ts';

type Case = {
	name: string;
	happened: Happened & { status?: number; failure?: string };
	span: Body;
};
type Pair = { input: string; expected: string };
const C = JSON.parse(
	readFileSync(new URL('../../../../contract/device_spans.json', import.meta.url), 'utf8')
) as {
	span_id_prefix: string;
	envelope: { path: string; resource: Record<string, string>; limits: Record<string, number> };
	failures: string[];
	cases: Case[];
	urls: Pair[];
	screens: Pair[];
	settings: {
		path: string;
		cases: {
			name: string;
			answer: unknown;
			code: Partial<Options>;
			consent: boolean;
			rate: number;
		}[];
	};
	sending: { cases: { trace_id: string; rate: number; error: boolean; sent: boolean }[] };
};
const T0 = 1_798_459_200_000;
const MIN = 60_000;
const API = 'https://api.shop.example';
const TARGET = { tracePropagationTargets: ['api.shop.example'] };

type Reply = { status: number; body?: unknown; url?: string } | { failure: string };
type XhrListener = () => void;

/** The phone, with a `fetch`, an `XMLHttpRequest`, frames and a navigation. */
class TracedPhone extends Phone {
	/** What Fita answers to `GET /v1/app`. */
	settings: () => Reply = () => ({ status: 200, body: { traces: { sample_rate: 1 } } });
	/** The app's network: how long it takes, and what comes. */
	network: (url: string) => Reply = () => ({ status: 200 });
	ms = 0;
	asked = 0;
	/** The requests that reached the app's network, with the `traceparent`. */
	calls: { url: string; traceparent: string | undefined }[] = [];
	actions: ((event?: unknown) => void)[] = [];
	states: (() => void)[] = [];
	route: { name: string; key?: string } | undefined = { name: 'home', key: 'home-1' };
	/** The native side's waiting `nextStart`, as in the real module: only the last one, and once. */
	private waitingStart: ((text: unknown) => void) | undefined;
	startsAsked = 0;
	readonly originalFetch: unknown;
	readonly originalOpen: unknown;

	constructor() {
		super();
		// eslint-disable-next-line @typescript-eslint/no-this-alias
		const phone = this;
		this.native.nextStart = () => {
			this.startsAsked++;
			return new Promise((resolve) => (this.waitingStart = resolve as (text: unknown) => void));
		};
		class Xhr {
			status = 0;
			timeout = 0;
			private url = '';
			private aborted = false;
			private headers: Record<string, string> = {};
			private listeners: Record<string, XhrListener[]> = {};
			open(_method: string, url: string) {
				this.url = url;
				this.headers = {};
			}
			setRequestHeader(name: string, value: string) {
				this.headers[name.toLowerCase()] = value;
			}
			// as in React Native, `once` is ignored
			addEventListener(type: string, listener: XhrListener) {
				(this.listeners[type] ??= []).push(listener);
			}
			private done(type: string) {
				for (const name of [type, 'loadend']) for (const each of this.listeners[name] ?? []) each();
			}
			abort() {
				this.aborted = true;
				this.done('abort');
			}
			send() {
				const own = this.url.startsWith(`${HOST}/v1/app`);
				if (own) phone.asked++;
				else phone.calls.push({ url: this.url, traceparent: this.headers['traceparent'] });
				const reply = own ? phone.settings() : phone.network(this.url);
				setTimeout(
					() => {
						if (this.aborted) return;
						if ('failure' in reply)
							return this.done(reply.failure === 'timeout' ? 'timeout' : 'error');
						this.status = reply.status;
						this.done('load');
					},
					own ? 0 : phone.ms
				);
			}
		}
		this.globals['XMLHttpRequest'] = Xhr;
		this.originalOpen = Xhr.prototype.open;
		// whatwg-fetch, as React Native ships it: the XMLHttpRequest goes out inside the call
		this.globals['fetch'] = (url: string, init?: RequestInit) =>
			new Promise<Response>((resolve, reject) => {
				const xhr = new (this.globals['XMLHttpRequest'] as typeof Xhr)();
				const reply = url.startsWith(`${HOST}/v1/app`) ? this.settings() : this.network(url);
				const fail = (error: Error) => setTimeout(() => reject(error), 0);
				xhr.addEventListener('load', () => {
					const { body, url: from = url } = reply as { body?: unknown; url?: string };
					const response = new Response(
						typeof body === 'string' ? body : JSON.stringify(body ?? {}),
						{
							status: xhr.status
						}
					);
					Object.defineProperty(response, 'url', { value: from });
					setTimeout(() => resolve(response), 0);
				});
				xhr.addEventListener('error', () => fail(new TypeError('Network request failed')));
				xhr.addEventListener('timeout', () => fail(new TypeError('Network request timed out')));
				xhr.addEventListener('abort', () =>
					fail(Object.assign(new Error('Aborted'), { name: 'AbortError' }))
				);
				xhr.open(init?.method ?? 'GET', url);
				new Headers(init?.headers).forEach((value, name) => xhr.setRequestHeader(name, value));
				init?.signal?.addEventListener('abort', () => xhr.abort());
				xhr.send();
			});
		this.originalFetch = this.globals['fetch'];
		this.globals['performance'] = { now: () => performance.now() };
		this.globals['requestAnimationFrame'] = (callback: () => void) => setTimeout(callback, 16);
	}

	readonly navigation = {
		isReady: () => true,
		getCurrentRoute: () => this.route,
		addListener: (event: string, callback: () => void) => {
			const list = event === 'state' ? this.states : this.actions;
			list.push(callback);
			return () => void list.splice(list.indexOf(callback), 1);
		}
	} as NavigationRef;

	/** The native side measured a start that ends now. */
	async opened(start: unknown, ms: unknown, at: unknown = Date.now() - Number(ms)): Promise<void> {
		const resolve = this.waitingStart;
		this.waitingStart = undefined;
		resolve?.(typeof start === 'string' ? JSON.stringify({ start, at, ms }) : start);
		await vi.advanceTimersByTimeAsync(1);
	}

	/** The app navigates: the action, `render` ms of React, and the new state. */
	async goTo(name: string, render: number, key = `${name}-1`): Promise<void> {
		for (const each of this.actions) each({ data: { noop: false } });
		await vi.advanceTimersByTimeAsync(render);
		this.route = { name, key };
		for (const each of this.states) each();
	}

	/** A request of the app; its failure is the app's. */
	async call(url: string, init?: RequestInit): Promise<void> {
		const f = this.globals['fetch'] as typeof fetch;
		const ended = f(url, init).then(
			() => {},
			() => {}
		);
		await vi.advanceTimersByTimeAsync(this.ms + 1);
		await ended;
	}

	bodies = (): Body[] =>
		this.sent.filter((r) => r.path === '/v1/traces').map((r) => JSON.parse(r.body) as Body);
	spans = (): Body[] =>
		this.bodies().flatMap((b) => b['resourceSpans'][0].scopeSpans[0].spans as Body[]);
	names = (): string[] => this.spans().map((s) => s['name'] as string);
}

const attribute = (span: Body, name: string): unknown =>
	(span['attributes'] as { key: string; value: Record<string, unknown> }[])
		.filter((a) => a.key === name)
		.map((a) => Object.values(a.value)[0])[0];

let phone: TracedPhone;
let clients: Fita[];

/** The app is open and Fita has already answered how much to send. */
async function open(o: Partial<Options> = {}): Promise<Fita> {
	const client = phone.start(o);
	clients.push(client);
	await vi.advanceTimersByTimeAsync(200);
	return client;
}
const flush = async (client: Fita) => {
	const done = client.flush(1000);
	await vi.advanceTimersByTimeAsync(1100);
	return done;
};

beforeEach(() => {
	vi.useFakeTimers({ now: T0 });
	phone = new TracedPhone();
	clients = [];
	// the visit of the contract, which was going on
	phone.disk.set('session', JSON.stringify({ id: 'visit0001', started: T0, last: T0 }));
});
afterEach(async () => {
	for (const c of clients) {
		const closed = c.close(10);
		await vi.advanceTimersByTimeAsync(20);
		await closed;
	}
	vi.useRealTimers();
});

describe('contract: from what happened to the span', () => {
	const ids = { traceId: '0af7651916cd43dd8448eb211c80319c', spanId: 'f17af17a00000001' };

	test.each(C.cases)('$name', ({ happened, span }) => {
		const own = spanOf(happened, T0, 'visit0001')!;
		expect(JSON.parse(toOtlp({ ...own }, ids, own))).toEqual(span);
	});

	test.each(C.urls)('the address $input', ({ input, expected }) => {
		expect(cleanAddress(input)?.url ?? '').toBe(expected);
	});

	test.each(C.screens)('the screen "$input"', ({ input, expected }) => {
		expect(screenTemplate(input)).toBe(expected);
	});

	// `offline`, `dns` and `tls` have no way to be told apart in JavaScript
	const seen = C.cases.filter(
		({ happened: h }) => !['offline', 'dns', 'tls'].includes(h.failure ?? '')
	);
	test.each(seen)('through the whole app, to the request: $name', async ({ happened, span }) => {
		const client = await open({
			...TARGET,
			navigation: phone.navigation,
			service: C.envelope.resource['service.name']!,
			release: C.envelope.resource['service.version']!
		});
		vi.setSystemTime(T0);
		if (happened.kind === 'app.start') {
			await phone.opened(happened.start, happened.ms, T0);
		} else if (happened.kind === 'screen') {
			// the two last frames are the drawing
			await phone.goTo(happened.screen, happened.ms - 32);
			await vi.advanceTimersByTimeAsync(40);
		} else if (happened.kind === 'request') {
			client.screen(happened.screen!);
			const { failure, method, status, url } = happened;
			const aborted = new AbortController();
			phone.ms = failure === 'abort' ? 9000 : happened.ms;
			phone.network = () => (failure ? { failure } : { status: status! });
			if (failure === 'abort') setTimeout(() => aborted.abort(), happened.ms);
			await phone.call(url, { method, signal: aborted.signal });
		}
		await flush(client);
		const [sent] = phone.spans();
		expect(phone.spans()).toHaveLength(1);
		expect(sent!['traceId']).toMatch(/^[0-9a-f]{32}$/);
		expect(sent!['spanId']).toMatch(new RegExp(`^${C.span_id_prefix}[0-9a-f]{8}$`));
		const { startTimeUnixNano: start, endTimeUnixNano: end, ...rest } = sent!;
		// fetch gives its answer in the timer after the network's
		const ms = Number((BigInt(end as string) - BigInt(start as string)) / 1_000_000n);
		const expected = 'ms' in happened ? happened.ms : 0;
		expect(ms - expected).toBeGreaterThanOrEqual(0);
		expect(ms - expected).toBeLessThanOrEqual(1);
		expect(start).toBe(span['startTimeUnixNano']);
		expect({ ...rest, ...ids }).toEqual({
			...Object.fromEntries(Object.entries(span).filter(([k]) => !k.endsWith('UnixNano')))
		});
	});

	test('the envelope: the app on top, the public key in the header', async () => {
		phone.info = { app: 'shop-android', version: '2.14.1', os: 'android' };
		const client = await open();
		await phone.call(`${API}/a`);
		await flush(client);
		const [request] = phone.sent.filter((r) => r.path === C.envelope.path);
		expect(request!.headers).toMatchObject({
			authorization: `Bearer ${PUB}`,
			'content-type': 'application/json'
		});
		const { attributes } = phone.bodies()[0]!['resourceSpans'][0].resource as Body;
		expect(
			Object.fromEntries(
				(attributes as { key: string; value: { stringValue: string } }[]).map((a) => [
					a.key,
					a.value.stringValue
				])
			)
		).toEqual(C.envelope.resource);
	});

	test('a request goes with at most the spans and the bytes Fita takes', async () => {
		const client = await open({ batch: { maxItems: 500 } });
		phone.answer = () => ({ status: 0 });
		for (let i = 0; i < 250; i++) await phone.call(`${API}/${'word/'.repeat(60)}${i}`);
		phone.sent = [];
		phone.answer = () => ({ status: 202 });
		await vi.advanceTimersByTimeAsync(6 * MIN);
		await flush(client);
		expect(new Set(phone.names()).size).toBe(250);
		const { body_bytes, spans } = C.envelope.limits;
		for (const { body } of phone.sent.filter((r) => r.path === '/v1/traces'))
			expect(body.length).toBeLessThanOrEqual(body_bytes!);
		for (const b of phone.bodies())
			expect(b['resourceSpans'][0].scopeSpans[0].spans.length).toBeLessThanOrEqual(spans!);
	});
});

describe('contract: which spans go', () => {
	test.each(C.sending.cases)(
		'$trace_id at $rate (failed: $error): $sent',
		({ trace_id, rate, error, sent }) => {
			const send = vi.fn<(ids: unknown, span: Span) => void>();
			const device = { hex: (n: number) => (n === 32 ? trace_id : '00000001') } as Device;
			const visit = { consented: true, sessionId: 'visit0001', screen: undefined } as Visit;
			const tracer = new Tracer(visit, device, () => 0, send);
			tracer.setRate(rate);
			tracer.request('GET', `${API}/a`).end(error ? 503 : 200);
			expect(send).toHaveBeenCalledTimes(sent ? 1 : 0);
			// an aborted one is not a failure: it follows the sampling
			send.mockClear();
			tracer.request('GET', `${API}/a`).end(0, 'abort');
			expect(send).toHaveBeenCalledTimes(sent && !error ? 1 : 0);
		}
	);

	test.each(C.settings.cases)('$name', async ({ answer, code, consent, rate }) => {
		phone.settings = () => (answer ? { status: 200, body: answer } : { failure: 'network' });
		if (answer && consent && !('traces' in code)) expect(readRate(answer)).toBe(rate);
		const client = await open({ ...code, ...(consent ? {} : { consent: 'pending' as const }) });
		// a failed one goes at any rate above 0
		phone.network = () => ({ status: 503 });
		await phone.call(`${API}/a`);
		await flush(client);
		expect(phone.spans()).toHaveLength(rate > 0 ? 1 : 0);
	});
});

describe('how much to send', () => {
	test('what happens before the answer waits for it, up to 30, and goes by it', async () => {
		phone.settings = () => ({ failure: 'network' });
		const client = await open();
		for (let i = 0; i < 40; i++) await phone.call(`${API}/${i}`);
		await flush(client);
		expect(phone.bodies()).toEqual([]);
		// asked again by itself, more and more slowly
		phone.settings = () => ({ status: 200, body: { traces: { sample_rate: 1 } } });
		await vi.advanceTimersByTimeAsync(MIN);
		await flush(client);
		expect(phone.names()).toEqual(Array.from({ length: 30 }, (_, i) => `GET /${i}`));
	});

	test('a Fita that never answers is asked again after 10 s, and an outage is not a flood', async () => {
		phone.settings = () => ({ status: 503 });
		await open();
		await vi.advanceTimersByTimeAsync(10 * MIN);
		// 1, 2, 4… 32 s, and then one a minute
		expect(phone.asked).toBeGreaterThan(10);
		expect(phone.asked).toBeLessThan(20);
		phone = new TracedPhone();
		const plain = phone.globals['fetch'] as typeof fetch;
		let asked = 0;
		phone.globals['fetch'] = (url: string) =>
			url.startsWith(HOST) ? (asked++, new Promise(() => {})) : plain(url);
		await open();
		expect(asked).toBe(1);
		await vi.advanceTimersByTimeAsync(11_500);
		expect(asked).toBe(2);
	});

	test('with 0, nothing goes, and the fetch and the XMLHttpRequest are again the app’s own', async () => {
		phone.settings = () => ({ status: 200, body: { traces: { sample_rate: 0 } } });
		const client = phone.start();
		clients.push(client);
		expect(phone.globals['fetch']).not.toBe(phone.originalFetch);
		phone.network = () => ({ status: 503 });
		await phone.call(`${API}/a`);
		await vi.advanceTimersByTimeAsync(200);
		await flush(client);
		expect(phone.bodies()).toEqual([]);
		expect(phone.globals['fetch']).toBe(phone.originalFetch);
		const xhr = phone.globals['XMLHttpRequest'] as { prototype: { open: unknown } };
		expect(xhr.prototype.open).toBe(phone.originalOpen);
	});

	test('the answer is good for 5 minutes, also in the next launch; then the app asks again', async () => {
		const client = await open();
		await phone.call(`${API}/a`);
		expect(phone.asked).toBe(1);
		await client.close(10).catch(() => {});
		await open();
		expect(phone.asked).toBe(1);
		phone.settings = () => ({ status: 200, body: { traces: { sample_rate: 0 } } });
		await vi.advanceTimersByTimeAsync(5 * MIN);
		// the last answer applies while the new one doesn't come
		await phone.call(`${API}/b`);
		await vi.advanceTimersByTimeAsync(5100);
		expect(phone.asked).toBe(2);
		await phone.call(`${API}/c`);
		await flush(clients.at(-1)!);
		expect(phone.names()).not.toContain('GET /c');
		// turned on again: whoever comes back to the app asks
		phone.settings = () => ({ status: 200, body: { traces: { sample_rate: 1 } } });
		await vi.advanceTimersByTimeAsync(5 * MIN);
		phone.goes('background');
		phone.goes('active');
		await vi.advanceTimersByTimeAsync(10);
		await phone.call(`${API}/d`);
		await flush(clients.at(-1)!);
		expect(phone.names()).toContain('GET /d');
	});

	test.each([
		['another key', { key: 'fita_br_pub_other1234567890', host: HOST, at: T0, rate: 1 }],
		['another host', { key: PUB, host: 'https://collector.example', at: T0, rate: 1 }],
		['an old answer', { key: PUB, host: HOST, at: T0 - 5 * MIN, rate: 1 }],
		['a clock that went back', { key: PUB, host: HOST, at: T0 + MIN, rate: 1 }]
	])('a stored answer of %s does not count', async (_what, saved) => {
		phone.disk.set('traces', JSON.stringify(saved));
		await open();
		expect(phone.asked).toBe(1);
	});

	test.each([
		['a key Fita refuses', { status: 401 }],
		['a Fita that does not know the question', { status: 404 }],
		['a redirect to another address', { status: 200, url: 'https://other.example/v1/app' }]
	])('%s turns them off until the next launch', async (_what, reply) => {
		phone.settings = () => ({ body: { traces: { sample_rate: 1 } }, ...reply });
		const client = await open();
		await phone.call(`${API}/a`);
		await vi.advanceTimersByTimeAsync(10 * MIN);
		phone.goes('background');
		phone.goes('active');
		await flush(client);
		expect([phone.asked, phone.bodies()]).toEqual([1, []]);
		expect(phone.warnings).toEqual([]);
	});

	test('403 public_key: off in the project, nothing more is sent in this run, without a warning', async () => {
		phone.answer = ({ path }) =>
			path === '/v1/traces'
				? { status: 403, body: '{"error":{"code":"public_key"}}' }
				: { status: 202 };
		const client = await open();
		await phone.call(`${API}/a`);
		await flush(client);
		expect(phone.bodies()).toHaveLength(1);
		await phone.call(`${API}/b`);
		client.info('the rest carries on');
		await vi.advanceTimersByTimeAsync(10 * MIN);
		await flush(client);
		expect(phone.bodies()).toHaveLength(1);
		expect(phone.logs()).toHaveLength(1);
		expect(phone.disk.has('queue-spans')).toBe(false);
		expect(phone.warnings).toEqual([]);
	});

	test('another refusal is warned about', async () => {
		phone.answer = ({ path }) => ({ status: path === '/v1/traces' ? 413 : 202 });
		const client = await open();
		await phone.call(`${API}/a`);
		await flush(client);
		expect(phone.warnings).toEqual([expect.stringContaining('traces: rejected (413')]);
	});
});

describe('consent', () => {
	test('pending: Fita is not even asked, and what happened before the yes is never sent', async () => {
		const client = await open({ consent: 'pending' });
		await phone.call(`${API}/before`);
		expect(phone.asked).toBe(0);
		expect(phone.globals['fetch']).toBe(phone.originalFetch);
		client.consent(true);
		await vi.advanceTimersByTimeAsync(10);
		await phone.call(`${API}/after`);
		await flush(client);
		expect(phone.names()).toEqual(['GET /after']);
	});

	test('withdrawn: what was waiting is thrown away, on the device too', async () => {
		phone.answer = () => ({ status: 0 });
		const client = await open();
		await phone.call(`${API}/a`);
		phone.goes('background');
		expect(phone.disk.get('queue-spans')).toContain('visit0001');
		client.consent(false);
		expect(phone.disk.has('queue-spans')).toBe(false);
		phone.answer = () => ({ status: 202 });
		phone.sent = [];
		await phone.call(`${API}/b`);
		await vi.advanceTimersByTimeAsync(10 * MIN);
		await flush(client);
		expect(phone.bodies()).toEqual([]);
	});

	test('withdrawn before the answer: the app stops asking', async () => {
		phone.settings = () => ({ failure: 'network' });
		const client = await open();
		client.consent(false);
		await vi.advanceTimersByTimeAsync(2000);
		const { asked } = phone;
		await vi.advanceTimersByTimeAsync(10 * MIN);
		expect(phone.asked).toBe(asked);
	});
});

describe('offline', () => {
	test('the call that never left waits on the device, and goes in the next launch', async () => {
		const first = await open();
		phone.answer = () => ({ status: 0 });
		phone.network = () => ({ failure: 'network' });
		await phone.call(`${API}/cart`);
		const closed = first.close(10);
		await vi.advanceTimersByTimeAsync(20);
		await closed;
		expect(phone.disk.get('queue-spans')).toContain('/cart');

		phone.sent = [];
		phone.answer = () => ({ status: 202 });
		// before Fita's answer, not even the stored ones go, and their file stays
		await vi.advanceTimersByTimeAsync(6 * MIN);
		phone.settings = () => ({ failure: 'network' });
		const second = await open();
		second.info('x');
		phone.goes('background');
		await flush(second);
		expect(phone.bodies()).toEqual([]);
		expect(phone.disk.get('queue-spans')).toContain('/cart');
		phone.settings = () => ({ status: 200, body: { traces: { sample_rate: 0.1 } } });
		await vi.advanceTimersByTimeAsync(MIN);
		await flush(second);
		expect(phone.names()).toEqual(['GET /cart']);
		expect(attribute(phone.spans()[0]!, 'error.type')).toBe('network');
		expect(phone.disk.has('queue-spans')).toBe(false);
	});

	test('turned off in the meantime, the stored ones are thrown away', async () => {
		phone.disk.set('queue-spans', JSON.stringify([['{}', 1, T0]]));
		phone.settings = () => ({ status: 200, body: { traces: { sample_rate: 0 } } });
		await open();
		expect(phone.disk.has('queue-spans')).toBe(false);
	});

	test('a full queue drops the ones that went well first, and never touches an error', async () => {
		phone.answer = () => ({ status: 0 });
		const client = await open();
		client.captureError(new Error('the one that matters'));
		phone.network = () => ({ status: 503 });
		await phone.call(`${API}/failed`);
		phone.network = () => ({ status: 200 });
		for (let i = 0; i < 700; i++) await phone.call(`${API}/${'word/'.repeat(80)}${i}`);
		phone.goes('background');
		const saved = phone.disk.get('queue-spans')!;
		expect(saved).toContain('/failed');
		expect(saved).not.toContain('word/0"');
		expect(saved.length).toBeLessThan(700 * 1024);
		expect(phone.disk.get('queue-errors')).toContain('the one that matters');
	});
});

describe('the traceparent and the span', () => {
	test("to a target, the header carries the span's ids; to any other address, the span goes and the header does not", async () => {
		const client = await open(TARGET);
		await phone.call(`${API}/order`);
		await phone.call('https://third.example/pay');
		await flush(client);
		const [order, pay] = phone.spans();
		expect(phone.names()).toEqual(['GET /order', 'GET /pay']);
		expect(phone.calls[0]!.traceparent).toBe(`00-${order!['traceId']}-${order!['spanId']}-01`);
		expect(phone.calls[1]!.traceparent).toBeUndefined();
		expect(pay!['traceId']).not.toBe(order!['traceId']);
	});

	test.each([
		['off in Fita', { sample_rate: 0 }, {}],
		['off in the code', { sample_rate: 1 }, { traces: false }]
	])('%s, the header still goes to the targets, and only to them', async (_what, traces, code) => {
		phone.settings = () => ({ status: 200, body: { traces } });
		const client = await open({ ...TARGET, ...code });
		await phone.call(`${API}/order`);
		await phone.call('https://third.example/pay');
		await flush(client);
		expect(phone.calls.map((c) => c.traceparent?.slice(36, 44))).toEqual([
			C.span_id_prefix,
			undefined
		]);
		expect(phone.bodies()).toEqual([]);
		if ('traces' in code) expect(phone.asked).toBe(0);
	});

	test('in development, nothing is asked and nothing goes', async () => {
		const client = await open({ env: 'development' });
		await phone.call(`${API}/order`);
		await flush(client);
		expect([phone.asked, phone.sent]).toEqual([0, []]);
	});

	test('a header the app set stays, and the request is a span all the same', async () => {
		const client = await open(TARGET);
		await phone.call(`${API}/order`, { headers: { traceparent: 'from-app' } });
		await flush(client);
		expect(phone.calls[0]!.traceparent).toBe('from-app');
		expect(phone.names()).toEqual(['GET /order']);
	});

	test('XMLHttpRequest: one span per request, also when the app uses the same object again', async () => {
		const client = await open();
		type Xhr = { open(m: string, u: string): void; send(): void };
		const xhr = new (phone.globals['XMLHttpRequest'] as new () => Xhr)();
		for (const path of ['a', 'b']) {
			xhr.open('POST', `${API}/${path}`);
			xhr.send();
			await vi.advanceTimersByTimeAsync(5);
		}
		await flush(client);
		expect(phone.names()).toEqual(['POST /a', 'POST /b']);
	});

	test('why it failed comes from the XMLHttpRequest inside fetch: a timeout is not a dropped connection', async () => {
		const client = await open();
		phone.network = () => ({ failure: 'timeout' });
		await phone.call(`${API}/slow`);
		await flush(client);
		expect(attribute(phone.spans()[0]!, 'error.type')).toBe('timeout');
	});

	test('nothing personal: the query, the filled-in screen, the headers and the body stay on the device', async () => {
		const client = await open({ redact: ['coupon'], traces: true });
		client.screen('/user/ana@example.com/8123');
		await phone.call(`${API}/users/529.982.247-25/orders?token=must-not-leak#must-not-leak`, {
			method: 'post',
			body: 'must-not-leak',
			headers: { authorization: 'must-not-leak' }
		});
		await flush(client);
		const [span] = phone.spans();
		expect(attribute(span!, 'fita.page')).toBe('/user/:id/:id');
		expect(span!['name']).toBe('POST /users/[redacted]/orders');
		const text = JSON.stringify(phone.bodies());
		expect(text).not.toMatch(/must-not-leak|ana@|529\.982|8123/);
	});

	test('beforeSend sees the span, may drop it, and cannot change its ids', async () => {
		const client = await open({
			beforeSend: (item) => {
				if (item.type !== 'span') return item;
				if (item.data['name'] === 'GET /drop') return null;
				return { ...item, data: { traceId: 'x', name: 'GET /mine', attributes: 7 } };
			}
		});
		await phone.call(`${API}/drop`);
		await phone.call(`${API}/keep`);
		await flush(client);
		expect(phone.spans()).toEqual([
			expect.objectContaining({
				name: 'GET /mine',
				traceId: expect.stringMatching(/^[0-9a-f]{32}$/),
				attributes: []
			})
		]);
	});

	test('a clock that changes in the middle of a request does not change how long it took', async () => {
		const client = await open();
		phone.ms = 300;
		const call = phone.call(`${API}/a`);
		vi.setSystemTime(T0 - 60 * MIN);
		await call;
		await flush(client);
		const [{ startTimeUnixNano: from, endTimeUnixNano: to }] = phone.spans() as [Body];
		expect(Number(BigInt(to) - BigInt(from)) / 1e6).toBeLessThan(310);
	});
});

describe('the screens', () => {
	const pages = () =>
		phone
			.spans()
			.filter((s) => attribute(s, 'fita.action') === 'screen')
			.map((s) => [
				attribute(s, 'fita.page'),
				Number(BigInt(s['endTimeUnixNano']) - BigInt(s['startTimeUnixNano'])) / 1e6
			]);
	const drawn = () => vi.advanceTimersByTimeAsync(40);
	const state = () => {
		for (const each of phone.states) each();
	};

	test('from the action to the second frame after the new state; the first screen belongs to the start', async () => {
		const client = await open({ navigation: phone.navigation });
		await phone.goTo('Checkout', 100);
		await drawn();
		// Expo Router's name, and back to a screen that was already there
		await phone.goTo('order/[id]', 50);
		await drawn();
		await phone.goTo('Checkout', 5);
		await drawn();
		await flush(client);
		expect(pages()).toEqual([
			['/Checkout', 132],
			['/order/[id]', 82],
			['/Checkout', 37]
		]);
	});

	test('a redirect, or the navigator inside that mounts later, is one wait: only the screen that was drawn', async () => {
		const client = await open({ navigation: phone.navigation });
		await phone.goTo('Tabs', 100);
		await vi.advanceTimersByTimeAsync(10);
		phone.route = { name: 'Feed', key: 'feed-1' };
		state();
		await drawn();
		await flush(client);
		expect(pages()).toEqual([['/Feed', 142]]);
	});

	test('nothing goes without a known beginning: other parameters, an action that changed nothing, a new state on its own, fita.screen', async () => {
		const client = await open({ navigation: phone.navigation });
		await phone.goTo('home', 10);
		await drawn();
		for (const each of phone.actions) each({ data: { noop: true } });
		await vi.advanceTimersByTimeAsync(3000);
		phone.route = { name: 'Reset', key: 'reset-1' };
		state();
		await drawn();
		phone.route = undefined;
		state();
		client.screen('by-hand');
		await drawn();
		await flush(client);
		expect(pages()).toEqual([]);
	});

	test('nor when the app left the screen in the middle, nor past 10 s', async () => {
		const client = await open({ navigation: phone.navigation });
		await phone.goTo('Checkout', 100);
		phone.goes('background');
		await vi.advanceTimersByTimeAsync(5 * MIN);
		phone.goes('active');
		await drawn();
		await phone.goTo('Slow', 10_000);
		await drawn();
		await flush(client);
		expect(pages()).toEqual([]);
	});

	test('a navigation without the action event, or with no frames, only loses the times', async () => {
		delete phone.globals['requestAnimationFrame'];
		const client = await open({ navigation: phone.navigation });
		await phone.goTo('Checkout', 100);
		await drawn();
		await flush(client);
		expect(pages()).toEqual([]);
		expect(phone.events('pageview').map((e) => e['path'])).toEqual(['/home', '/Checkout']);
		expect(phone.warnings).toEqual([]);
	});
});

describe("the app's start", () => {
	const starts = () => phone.spans().map((s) => [s['name'], s['startTimeUnixNano']]);

	test('each one the native side measures goes, also before Fita answers', async () => {
		phone.settings = () => ({ failure: 'network' });
		const client = await open();
		await phone.opened('cold', 812, T0 - 700);
		phone.settings = () => ({ status: 200, body: { traces: { sample_rate: 1 } } });
		await vi.advanceTimersByTimeAsync(MIN);
		await phone.opened('warm', 240, T0 + 5 * MIN);
		await flush(client);
		expect(starts()).toEqual([
			['app.start cold', `${T0 - 700}000000`],
			['app.start warm', `${T0 + 5 * MIN}000000`]
		]);
	});

	test('an app built before the module measured it, with this JavaScript, only has no starts', async () => {
		delete phone.native.nextStart;
		const client = await open();
		await phone.call(`${API}/a`);
		await flush(client);
		expect(phone.names()).toEqual(['GET /a']);
		expect(phone.warnings).toEqual([]);
	});

	test.each([
		['an empty text', '', 0],
		['nothing', null, 0],
		['another kind', 'hot', 100],
		['no time', 'cold', null],
		['a negative time', 'cold', -1]
	])('%s from the native side is no start, and is not asked again', async (_what, start, ms) => {
		const client = await open();
		await phone.opened(start, ms, T0);
		await flush(client);
		expect([phone.startsAsked, phone.bodies()]).toEqual([1, []]);
		expect(phone.warnings).toEqual([]);
	});

	test('a time that says nothing does not go, and the next one does', async () => {
		const client = await open();
		await phone.opened('cold', 60_001);
		await phone.opened('warm', 10_001);
		await phone.opened('warm', 300);
		await flush(client);
		expect(phone.names()).toEqual(['app.start warm']);
	});

	test.each([
		['without consent', { consent: 'pending' as const }],
		['with `traces: false`', { traces: false }],
		['in development', { env: 'development' }]
	])('%s it does not go, not even later', async (_what, options) => {
		const client = await open(options);
		await phone.opened('cold', 812);
		client.consent(true);
		await vi.advanceTimersByTimeAsync(200);
		await flush(client);
		expect(phone.bodies()).toEqual([]);
	});

	test('a native side that fails, right away or later, never reaches the app; after close, nothing is asked', async () => {
		phone.native.nextStart = boom;
		await open();
		phone.native.nextStart = () => Promise.reject(new Error('gone'));
		await open();
		phone = new TracedPhone();
		const client = await open();
		const closed = client.close(10);
		await vi.advanceTimersByTimeAsync(20);
		await closed;
		await phone.opened('warm', 300);
		expect([phone.startsAsked, phone.bodies()]).toEqual([1, []]);
	});
});

describe('the app never notices', () => {
	test('errors, logs and events are the same with the traces on and off', async () => {
		const error = new Error('gateway down');
		const run = async (traces: boolean) => {
			phone = new TracedPhone();
			phone.disk.set(
				'session',
				JSON.stringify({ id: 'visit0001', started: Date.now(), last: Date.now() })
			);
			phone.disk.set('visitor', '"visitor0001"');
			const client = await open({ navigation: phone.navigation, ...(traces ? {} : { traces }) });
			client.info('charging', { order: 7 });
			client.track('purchased');
			client.captureError(error);
			await phone.goTo('Checkout', 10);
			// its first drawing
			await vi.advanceTimersByTimeAsync(40);
			await phone.call(`${API}/a`);
			await flush(client);
			const bare = (item: Body) => ({ ...item, event_id: '', dt: '', timestamp: 0 });
			const out = [phone.logs(), phone.events(), phone.errors()].map((list) => list.map(bare));
			return { out, spans: phone.spans().length };
		};
		const on = await run(true);
		const off = await run(false);
		expect(on.out).toEqual(off.out);
		expect([on.spans, off.spans]).toEqual([2, 0]);
	});

	test('the answer and the failure of a request are the app’s own', async () => {
		await open();
		const f = phone.globals['fetch'] as typeof fetch;
		phone.network = () => ({ status: 418, body: { tea: true } });
		const [response] = await Promise.all([f(`${API}/a`), vi.advanceTimersByTimeAsync(5)]);
		expect([response.status, await response.json()]).toEqual([418, { tea: true }]);
		phone.network = () => ({ failure: 'network' });
		const [error] = await Promise.all([
			f(`${API}/a`).catch((e: unknown) => e),
			vi.advanceTimersByTimeAsync(5)
		]);
		expect(error).toEqual(new TypeError('Network request failed'));
	});

	test('a device with no random numbers left, a clock and a fetch that break: the calls still go', async () => {
		const client = await open(TARGET);
		phone.globals['performance'] = { now: boom };
		await phone.call(`${API}/a`);
		phone.globals['performance'] = {};
		phone.native.random = () => '';
		for (let i = 0; i < 30; i++) await phone.call(`${API}/${i}`);
		expect(phone.calls).toHaveLength(31);
		await flush(client);
		phone = new TracedPhone();
		phone.globals['fetch'] = boom;
		const other = await open();
		other.info('goes out');
		await flush(other);
		expect(phone.logs()).toHaveLength(1);
	});

	test('after close, the fetch and the XMLHttpRequest are the ones from before', async () => {
		const client = await open({ ...TARGET, navigation: phone.navigation });
		await flush(client);
		await client.close(10);
		expect(phone.globals['fetch']).toBe(phone.originalFetch);
		expect([phone.actions, phone.states]).toEqual([[], []]);
	});
});

test('the text on top of the body goes whole, and what is not known does not go', () => {
	const body = otlpBody([], { 'service.name': 'shop\ud83d', empty: '', none: undefined });
	expect((JSON.parse(body) as Body)['resourceSpans'][0].resource.attributes).toEqual([
		{ key: 'service.name', value: { stringValue: 'shop\ufffd' } }
	]);
});

test('an address with an unencoded space or backslash, and one that hides its host', () => {
	expect(cleanAddress('HTTPS://API.shop.example:443/a b\\c')?.url).toBe(`${API}/a%20b/c`);
	expect(cleanAddress('http://a\\@b.example/x')).toBeUndefined();
	expect(cleanAddress('https://ana:se/cret@b.example/x')).toBeUndefined();
	expect(cleanAddress('http://[::1]:8080/x')?.url).toBe('http://[::1]:8080/x');
	expect(cleanAddress('/relative')).toBeUndefined();
});
