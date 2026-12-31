// The React Native client with a fake native module (the disk in memory and the requests recorded), and fake
// AppState, ErrorUtils, Hermes tracker and XMLHttpRequest. The common code (redaction, the key, the envelope)
// has its contract in shared/; here the contract goes through the whole client, from `info` to the queue.
import { randomBytes } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { afterEach, beforeEach, describe, expect, test, vi } from 'vitest';

import { createClient } from '../src/client.ts';
import type { NativeFita } from '../src/native.ts';
import { sendResult } from '../src/response.ts';
import type { Fita, Options } from '../src/types.ts';
import { safeHost, targetMatches } from '../src/urls.ts';

const PUB = 'fita_br_pub_test1234567890';
const HOST = 'https://in-br.fita.sh';

const contract = <T>(name: string): T =>
	JSON.parse(readFileSync(new URL(`../../../../contract/${name}`, import.meta.url), 'utf8')) as T;

type Sent = { url: string; headers: Record<string, string>; body: string };
type Disk = Map<string, string>;

let disk: Disk;
let sent: Sent[];
let answer: (req: Sent) => { status: number; body?: string; retryAfter?: string };
let flagAnswer: Record<string, { variant: string; value: string }>;
let warnings: string[];
let nativeCalls: string[];
let appListeners: Array<(state: string) => void>;
let errorHandler: ((error: unknown, isFatal?: boolean) => void) | undefined;
let rejectionTracker: { onUnhandled: (id: number, r: unknown) => void } | undefined;
let globals: Record<string, unknown>;
let clients: Fita[];

function fakeNative(info: Record<string, unknown> = {}): NativeFita {
	let started = false;
	return {
		read: (name) => disk.get(name) ?? null,
		write: (name, text) => (disk.set(name, text), true),
		remove: (name) => (disk.delete(name), true),
		info: () =>
			JSON.stringify({
				app: 'com.shop.app',
				version: '2.14.1',
				os: 'android',
				processStart: Date.now() - 800,
				firstStart: true,
				contexts: { os: { name: 'Android', version: '16' } },
				...info
			}),
		random: (n) => randomBytes(n).toString('hex'),
		startNative: (options) => {
			nativeCalls.push(`startNative ${options}`);
			started = true;
			return true;
		},
		identify: (id) => void nativeCalls.push(`identify ${id}`),
		setContext: (c) => void nativeCalls.push(`setContext ${c}`),
		close: () => void nativeCalls.push(`close ${started}`),
		send: async (url, headers, body) => {
			const req = { url, headers: JSON.parse(headers) as Record<string, string>, body };
			if (url.endsWith('/v1/flags')) {
				sent.push(req);
				return JSON.stringify({ status: 200, body: JSON.stringify({ flags: flagAnswer }) });
			}
			sent.push(req);
			return JSON.stringify(answer(req));
		}
	};
}

function fakeConsole(): Console {
	const keep =
		(into: string[] | null) =>
		(...args: unknown[]) =>
			into?.push(args.map(String).join(' '));
	return {
		debug: keep(null),
		log: keep(null),
		info: keep(null),
		warn: keep(warnings),
		error: keep(warnings)
	} as unknown as Console;
}

function start(
	o: Partial<Options> = {},
	native: NativeFita | null = fakeNative(),
	console = fakeConsole()
): Fita {
	const client = createClient({
		native,
		console,
		global: globals,
		appState: {
			currentState: 'active',
			addEventListener: (_type, listener) => {
				appListeners.push(listener);
				return { remove: () => (appListeners = appListeners.filter((l) => l !== listener)) };
			}
		}
	});
	client.init({ key: PUB, ...o });
	clients.push(client);
	return client;
}

const bodies = (path: string) =>
	sent
		.filter((r) => r.url === `${HOST}${path}`)
		.flatMap((r) => JSON.parse(r.body) as Record<string, unknown>[]);
const envelopes = () =>
	sent
		.filter((r) => r.url === `${HOST}/api/1/envelope/`)
		.map((r) => JSON.parse(r.body.split('\n')[2]!) as Record<string, unknown>);

beforeEach(() => {
	disk = new Map();
	sent = [];
	warnings = [];
	nativeCalls = [];
	appListeners = [];
	clients = [];
	answer = () => ({ status: 202 });
	flagAnswer = { 'new-checkout': { variant: 'on', value: '' } };
	errorHandler = undefined;
	rejectionTracker = undefined;
	globals = {
		__DEV__: false,
		ErrorUtils: {
			getGlobalHandler: () => errorHandler,
			setGlobalHandler: (h: typeof errorHandler) => (errorHandler = h)
		},
		HermesInternal: {
			enablePromiseRejectionTracker: (o: typeof rejectionTracker) => (rejectionTracker = o)
		}
	};
});

afterEach(async () => {
	vi.useRealTimers();
	for (const c of clients) await c.close(10);
});

describe('starting', () => {
	test('the secret key, the API one, no key and an HTTP host outside this machine: the SDK does not start and warns', async () => {
		for (const key of ['fita_br_sec_test1234567890', 'fita_br_api_test1234567890', '']) {
			const c = start({ key });
			c.info('nothing');
			expect(await c.flush(50)).toBe(false);
		}
		const c = start({ host: 'http://collector.example' });
		c.info('nothing');
		expect(sent).toEqual([]);
		expect(warnings.join('\n')).toMatch(/SECRET/);
		expect(warnings.join('\n')).toMatch(/host must be HTTPS/);
	});

	test('without the native module (the app was not rebuilt): does not start, warns, and nothing throws', async () => {
		const c = start({}, null);
		expect(() => {
			c.info('x');
			c.track('y');
			c.identify('u_1');
			c.screen('checkout');
		}).not.toThrow();
		expect(c.flag('new-checkout', true)).toBe(true);
		expect(await c.ready(10)).toBe(false);
		expect(warnings.join('\n')).toMatch(/Fita's native module is not in the app/);
	});

	test('the contract for keys and hosts (contract/keys.json), through init', () => {
		const K = contract<{ hosts: { input: string; expected: string | null }[] }>('keys.json');
		for (const { input, expected } of K.hosts)
			expect([input, safeHost(input)]).toEqual([input, expected]);
		expect(safeHost('https://a.example\\@b.example')).toBeNull();
		expect(safeHost('https://user:password@collector.example')).toBeNull();
	});

	test('starts the native SDK only for crashes, with the same host, environment, service and version', () => {
		start({ host: 'https://collector.example/fita', env: 'staging' });
		const opts = JSON.parse(
			nativeCalls.find((c) => c.startsWith('startNative'))!.slice('startNative '.length)
		);
		expect(opts).toEqual({
			key: PUB,
			host: 'https://collector.example/fita',
			env: 'staging',
			service: 'com.shop.app',
			release: '2.14.1'
		});
	});
});

describe('what goes to Fita', () => {
	test('the launch, the screen through React Navigation and the event go out as on Android and iOS', async () => {
		let route = 'home';
		let ready = false;
		const listeners: Array<() => void> = [];
		const navigation = {
			isReady: () => ready,
			getCurrentRoute: () => ({ name: route }),
			addListener: (_e: 'state', cb: () => void) => (listeners.push(cb), () => {})
		};
		vi.useFakeTimers({ toFake: ['setTimeout', 'setInterval', 'clearTimeout', 'clearInterval'] });
		const c = start({ navigation: { current: navigation } });
		ready = true;
		await vi.advanceTimersByTimeAsync(150);
		route = 'Checkout';
		for (const l of listeners) l();
		c.track('purchased', { revenue: 129.9, order: 88231 });
		vi.useRealTimers();
		expect(await c.flush(1000)).toBe(true);
		const events = bodies('/v1/events');
		const [open, home, checkout, purchased] = events;
		expect(open).toMatchObject({
			type: 'event',
			name: 'app.open',
			properties: { cold: true },
			device: 'app'
		});
		expect((open!['properties'] as { start_ms: number }).start_ms).toBeGreaterThanOrEqual(800);
		// the path with the slash, as in the other mobile SDKs, and the route's name as the app wrote it
		expect(home).toMatchObject({ type: 'pageview', path: '/home', device: 'app' });
		expect(checkout).toMatchObject({ type: 'pageview', path: '/Checkout', device: 'app' });
		expect(purchased).toMatchObject({
			type: 'event',
			name: 'purchased',
			path: '/Checkout',
			properties: { revenue: 129.9 }
		});
		for (const e of events) {
			expect(e['visitor_id']).toMatch(/^[a-z0-9]{22}$/);
			expect(e['session_id']).toMatch(/^[a-z0-9]{22}$/);
			expect(e['env']).toBe('production');
		}
		expect(disk.get('visitor')).toBe(JSON.stringify(events[0]!['visitor_id']));
		const req = sent.find((r) => r.url.endsWith('/v1/events'))!;
		expect(req.headers).toMatchObject({
			authorization: `Bearer ${PUB}`,
			'user-agent': 'fita-sh-react-native/0.2.0'
		});
	});

	test('the log carries the user, the variant, the screen and the redaction; console.warn is sent, console.log is not', async () => {
		const out = fakeConsole();
		const c = start({}, fakeNative(), out);
		await c.ready(1000);
		c.identify('u_4932', { email: 'ana@example.com', company: 'Shop X' });
		await c.ready(1000);
		expect(c.flag('new-checkout', false)).toBe(true);
		expect(c.flag('internal-limit', false)).toBe(false);
		c.screen('checkout');
		c.info('charging order', { order: 88231, password: 'must-not-leak', cpf: '529.982.247-25' });
		out.warn('order 88231 confirmed');
		out.log('this stays only in the console');
		expect(await c.flush(1000)).toBe(true);
		const logs = bodies('/v1/logs');
		expect(logs).toHaveLength(2);
		expect(logs[0]).toMatchObject({
			message: 'charging order',
			level: 'info',
			user_id: 'u_4932',
			'flag.new-checkout': 'on',
			screen: '/checkout',
			service: 'com.shop.app',
			release: '2.14.1',
			password: '[redacted]',
			cpf: '[redacted]'
		});
		expect(logs[1]).toMatchObject({
			message: 'order 88231 confirmed',
			level: 'warn',
			logger: 'console'
		});
		expect(JSON.stringify(sent)).not.toMatch(/must-not-leak|529\.982/);
		const exposures = bodies('/v1/events').filter((e) => e['type'] === 'exposure');
		expect(exposures).toEqual([
			expect.objectContaining({ flag: 'new-checkout', variant: 'on', person_id: 'u_4932' })
		]);
		expect(nativeCalls).toContain('identify u_4932');
		expect(
			nativeCalls.some(
				(n) => n.includes('"flag.new-checkout":"on"') && n.includes('"screen":"/checkout"')
			)
		).toBe(true);
	});

	test('the redaction contract (contract/redact.json, fields) goes through the whole client', async () => {
		type Case = {
			name: string;
			options: { fields?: (string | { regex: string })[]; allow?: string[]; patterns?: boolean };
			input: unknown;
			expected: unknown;
		};
		const R = contract<{ fields: Case[]; v2: { replaces: string[]; fields: Case[] } }>(
			'redact.json'
		);
		const cases = R.fields.filter((c) => !R.v2.replaces.includes(c.name));
		for (const { options, input, expected } of [...cases, ...R.v2.fields]) {
			if (!input || typeof input !== 'object' || Array.isArray(input)) continue;
			sent = [];
			const c = start({
				redact: {
					...options,
					fields: (options.fields ?? []).map((f) =>
						typeof f === 'string' ? f : new RegExp(f.regex)
					)
				}
			});
			c.info('m', input as Record<string, unknown>);
			await c.flush(1000);
			const log = bodies('/v1/logs')[0]!;
			for (const k of Object.keys(expected as object))
				expect([k, log[k]]).toEqual([k, (expected as Record<string, unknown>)[k]]);
			await c.close(10);
		}
	});

	test('an error with a cause: the chain, the Hermes stack without the "address at", the user and the device', async () => {
		const c = start();
		c.identify('u_4932');
		c.screen('checkout');
		const cause = new Error('database timeout');
		const error = new Error('gateway down', { cause });
		error.stack =
			'Error: gateway down\n    at charge (address at index.android.bundle:1:2345)\n    at anonymous (address at index.android.bundle:1:99)\n    at tryCallOne (address at InternalBytecode.js:1:1180)';
		const id = c.captureError(error, { order: 88231 });
		expect(id).toMatch(/^[0-9a-f]{32}$/);
		expect(await c.flush(1000)).toBe(true);
		const [event] = envelopes();
		const values = (event!['exception'] as { values: Record<string, unknown>[] }).values;
		expect(values.map((v) => v['value'])).toEqual(['database timeout', 'gateway down']);
		expect(values[1]!['mechanism']).toEqual({ type: 'generic', handled: true });
		const frames = (values[1]!['stacktrace'] as { frames: Record<string, unknown>[] }).frames;
		expect(frames.at(-1)).toMatchObject({
			filename: 'index.android.bundle',
			function: 'charge',
			lineno: 1,
			colno: 2345
		});
		// Hermes's internal code is not the app's, and has no map
		expect(frames.map((f) => [f['filename'], f['in_app']])).toEqual([
			['InternalBytecode.js', false],
			['index.android.bundle', true],
			['index.android.bundle', true]
		]);
		expect(event).toMatchObject({
			event_id: id,
			platform: 'javascript',
			user: { id: 'u_4932' },
			release: '2.14.1',
			tags: { service: 'com.shop.app', screen: '/checkout' },
			contexts: { os: { name: 'Android' } },
			sdk: { name: 'fita-sh.react-native', version: '0.2.0' }
		});
		const req = sent.find((r) => r.url.endsWith('/api/1/envelope/'))!;
		expect(req.headers['x-sentry-auth']).toBe(
			`Sentry sentry_version=7, sentry_key=${PUB}, sentry_client=fita-sh-react-native/0.2.0`
		);
		expect(req.headers['authorization']).toBeUndefined();
	});

	test('pending consent: no Analytics and no id on the device; errors and logs are sent', async () => {
		const c = start({ consent: 'pending' });
		c.track('purchased');
		c.screen('checkout');
		c.info('log goes out');
		c.captureError(new Error('error goes out'));
		await c.flush(1000);
		expect(bodies('/v1/events')).toEqual([]);
		expect(bodies('/v1/logs')).toHaveLength(1);
		expect(envelopes()).toHaveLength(1);
		expect(disk.has('visitor')).toBe(false);
		c.consent(true);
		await c.flush(1000);
		expect(bodies('/v1/events')).toEqual([
			expect.objectContaining({ type: 'pageview', path: '/checkout' })
		]);
		expect(disk.has('visitor')).toBe(true);
		c.consent(false);
		expect(disk.has('visitor')).toBe(false);
	});
});

describe('offline and an app that crashes', () => {
	test('the queue is written to the device and goes out on the next launch; what is over 24 h old is left out', async () => {
		answer = () => ({ status: 0 });
		const first = start();
		first.info('stored');
		expect(await first.close(200)).toBe(false);
		const saved = JSON.parse(disk.get('queue-logs')!) as [string, number, number][];
		expect(saved.map(([text]) => (JSON.parse(text) as { message: string }).message)).toEqual([
			'stored'
		]);
		// an item from two days ago, which is no longer sent
		saved.push([JSON.stringify({ message: 'old' }), 1, Date.now() - 48 * 3600_000]);
		disk.set('queue-logs', JSON.stringify(saved));

		answer = () => ({ status: 202 });
		sent = [];
		const second = start();
		expect(await second.close(1000)).toBe(true);
		expect(bodies('/v1/logs').map((l) => l['message'])).toEqual(['stored']);
		expect(disk.has('queue-logs')).toBe(false);
	});

	// a Fita that receives and never answers: on the device, the request hangs until the HTTP timeout
	test('with a silent Fita, the app waits for nothing, and whatever asks to wait returns at the timeout', async () => {
		errorHandler = vi.fn();
		const native = { ...fakeNative(), send: () => new Promise<string>(() => {}) };
		const took = async (body: () => unknown) => {
			const started = performance.now();
			await body();
			return performance.now() - started;
		};
		let c!: Fita;
		expect(await took(() => void (c = start({}, native)))).toBeLessThan(100);
		const calls = () => {
			for (let i = 0; i < 200; i++) {
				expect(c.flag('new-checkout', true)).toBe(true);
				c.info('charging', { i });
				c.track('purchased', { i });
			}
			c.identify('u_1');
			c.screen('checkout');
			c.captureError(new Error('x'));
		};
		expect(await took(calls)).toBeLessThan(500);
		for (const name of ['ready', 'flush', 'close'] as const) {
			let answer: boolean | undefined;
			expect(await took(async () => (answer = await c[name](200)))).toBeLessThan(600);
			expect(answer).toBe(false);
		}
		expect(disk.get('queue-errors')).toBeTruthy();
	});

	test('a fatal error: stored on the device right away, up to 2 s for the request, and only then the previous handler', async () => {
		const previous = vi.fn();
		errorHandler = previous;
		answer = () => ({ status: 0 });
		start();
		const handler = errorHandler;
		expect(handler).not.toBe(previous);
		vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
		handler(new Error('unhandled crash'), true);
		// on disk before any waiting
		expect(disk.get('queue-errors')).toMatch(/unhandled crash/);
		expect(previous).not.toHaveBeenCalled();
		await vi.advanceTimersByTimeAsync(2600);
		expect(previous).toHaveBeenCalledTimes(1);
		expect(previous.mock.calls[0]![1]).toBe(true);
		expect(disk.get('queue-errors')).toMatch(/"handled\\":false/);
	});

	test('a non-fatal error is passed on right away; a promise rejected without a catch becomes an error', async () => {
		const previous = vi.fn();
		errorHandler = previous;
		const c = start();
		errorHandler(new Error('not fatal'), false);
		expect(previous).toHaveBeenCalledTimes(1);
		rejectionTracker!.onUnhandled(1, new Error('promise'));
		await c.flush(1000);
		const mechanisms = envelopes().map((e) => {
			const values = (e['exception'] as { values: Record<string, unknown>[] }).values;
			return [values.at(-1)!['value'], values.at(-1)!['mechanism']];
		});
		expect(mechanisms).toEqual([
			['not fatal', { type: 'onerror', handled: false }],
			['promise', { type: 'onunhandledrejection', handled: false }]
		]);
	});

	test('a redirect and a 4xx are rejections (warn and do not repeat); 5xx and offline are retried', () => {
		expect(sendResult({ status: 302 })).toEqual({
			ok: false,
			retry: false,
			status: 302,
			code: 'redirect'
		});
		expect(sendResult({ status: 401, body: '{"error":{"code":"bad_key"}}' })).toEqual({
			ok: false,
			retry: false,
			status: 401,
			code: 'bad_key'
		});
		expect(sendResult({ status: 503, retryAfter: '3' })).toEqual({
			ok: false,
			retry: true,
			retryAfterMs: 3000
		});
		expect(sendResult({ status: 0 })).toEqual({ ok: false, retry: true });
		expect(sendResult({ status: 202 })).toEqual({ ok: true });
	});

	test('the app comes back from the background: a warm launch, without a startup time, and the queue written when leaving', async () => {
		const c = start();
		await new Promise((r) => setTimeout(r, 5));
		c.info('before the background');
		for (const l of appListeners) l('background');
		expect(disk.get('queue-logs') ?? '').toMatch(/before the background/);
		for (const l of appListeners) l('active');
		await c.flush(1000);
		const opens = bodies('/v1/events').filter((e) => e['name'] === 'app.open');
		expect(opens.map((o) => o['properties'])).toEqual([
			{ cold: true, start_ms: expect.any(Number) },
			{ cold: false }
		]);
	});
});

describe('the text contract', () => {
	const T = contract<{ broken: { name: string; utf16?: number[]; expected: string }[] }>(
		'text.json'
	);

	test.each(T.broken.filter((c) => c.utf16))(
		'a half the app sent becomes U+FFFD in the queue, in the flags and on the native side: $name',
		async ({ utf16, expected }) => {
			const text = String.fromCharCode(...utf16!);
			flagAnswer = { 'new-checkout': { variant: text, value: '' } };
			const c = start({ service: text });
			c.identify(text, { company: text });
			await c.ready(1000);
			c.flag('new-checkout', false);
			c.info(text, { [text]: text });
			c.track(text);
			c.captureError(new Error(text));
			await c.flush(1000);

			// no body with the half written as an escape; a backslash written in the text comes doubled
			for (const r of sent) expect(r.body).not.toMatch(/(?<!\\)\\ud[89ab]\w\w(?!\\ud[c-f])/i);
			expect(bodies('/v1/logs')[0]).toMatchObject({ message: expected, [expected]: expected });
			expect(bodies('/v1/events').map((e) => e['name'])).toContain(expected);
			const ask = sent.filter((r) => r.url.endsWith('/v1/flags')).at(-1)!;
			expect(JSON.parse(ask.body)).toMatchObject({ context: { id: expected, company: expected } });
			expect(nativeCalls).toContain(`identify ${expected}`);
			const native = (name: string) =>
				JSON.parse(nativeCalls.findLast((n) => n.startsWith(name))!.slice(name.length)) as object;
			expect(native('startNative')).toMatchObject({ service: expected });
			expect(native('setContext')).toMatchObject({ tags: { 'flag.new-checkout': expected } });
		}
	);

	test('a name cut at the limit does not keep half an emoji', async () => {
		const c = start();
		c.track(`${'a'.repeat(199)}😀`);
		await c.flush(1000);
		expect(bodies('/v1/events').map((e) => e['name'])).toContain('a'.repeat(199));
	});
});

describe('what the other SDKs found', () => {
	test('the burst cap: what is over it is dropped, and said once', async () => {
		const c = start({ burst: { max: 3, periodMs: 60_000 }, logLevel: 'info' });
		for (let i = 0; i < 10; i++) c.info(`line ${i}`);
		c.error('an error is not buried');
		await c.flush(1000);
		expect(bodies('/v1/logs').map((l) => l['message'])).toEqual([
			'line 0',
			'line 1',
			'line 2',
			'an error is not buried',
			'fita: 7 logs dropped by the burst cap'
		]);
	});

	test('ignoreErrors: the ones that match have no id and are not sent', async () => {
		const c = start({ ignoreErrors: ['Network request failed', /^AbortError/] });
		expect(c.captureError(new Error('Network request failed'))).toBeUndefined();
		expect(c.captureError(new Error('the order has no total'))).toMatch(/^[0-9a-f]{32}$/);
		await c.flush(1000);
		expect(envelopes()).toHaveLength(1);
	});

	test('a send has at most the 100 lines Fita takes from a public key', async () => {
		const c = start({ batch: { maxItems: 500 } });
		for (let i = 0; i < 250; i++) c.info(`line ${i}`);
		await c.flush(3000);
		const sizes = sent
			.filter((r) => r.url === `${HOST}/v1/logs`)
			.map((r) => (JSON.parse(r.body) as unknown[]).length);
		expect(Math.max(...sizes)).toBeLessThanOrEqual(100);
		expect(bodies('/v1/logs')).toHaveLength(250);
	});

	test('with nobody signed in, identify sends nothing', async () => {
		const c = start();
		for (const id of [undefined, null, 'undefined', NaN, '', {}]) c.identify(id as never);
		c.info('nobody');
		await c.flush(1000);
		expect(bodies('/v1/events').filter((e) => e['type'] === 'identify')).toEqual([]);
		expect(bodies('/v1/logs')[0]).not.toHaveProperty('user_id');
	});

	test("an error in place of a log's fields goes with its cause", async () => {
		const c = start();
		c.error('failed', new Error('gateway down', { cause: new Error('timeout') }));
		await c.flush(1000);
		expect(bodies('/v1/logs')[0]!['error']).toMatchObject({
			message: 'gateway down',
			cause: { message: 'timeout' }
		});
	});

	test("the same user's stored flags don't answer for their new plan", async () => {
		const native = fakeNative();
		const send = native.send.bind(native);
		let isMute = false;
		native.send = (url, ...rest) =>
			isMute && url.endsWith('/v1/flags') ? new Promise(() => {}) : send(url, ...rest);
		const c = start({}, native);
		c.identify('u_1', { properties: { plan: 'free' } });
		expect(await c.ready(1000)).toBe(true);
		await c.flush(1000);
		isMute = true;
		c.identify('u_1', { properties: { plan: 'pro' } });
		expect(await c.ready(50)).toBe(false);
	});
});

describe('the traceparent', () => {
	test('the beginning of a URL does not go on into another host', () => {
		const target = ['https://api.shop.example'];
		expect(targetMatches('https://api.shop.example/a', target)).toBe(true);
		expect(targetMatches('https://api.shop.example.other.example/a', target)).toBe(false);
	});

	test("only to the targets, through fetch and XMLHttpRequest, with the device's mark, without repeating the header", async () => {
		const { span_id_prefix: mark } = contract<{ span_id_prefix: string }>('browser.json');
		const marked = new RegExp(`^00-[0-9a-f]{32}-${mark}[0-9a-f]{8}-01$`);
		const fetched: { url: string; traceparent: string | null }[] = [];
		globals['fetch'] = async (url: string, init?: RequestInit) => {
			fetched.push({ url, traceparent: new Headers(init?.headers).get('traceparent') });
			return new Response('');
		};
		const headersSet: string[][] = [];
		class Xhr {
			open(_m: string, _u: string) {}
			setRequestHeader(name: string, value: string) {
				headersSet.push([name, value]);
			}
			send() {}
		}
		globals['XMLHttpRequest'] = Xhr;
		start({ tracePropagationTargets: ['api.shop.example', 'https://other.example/v1'] });
		const f = globals['fetch'] as typeof fetch;
		await f('https://api.shop.example/order?token=x');
		await f('https://cdn.api.shop.example/a');
		await f('https://third.example/a');
		await f('https://other.example/v2');
		expect(fetched.map((x) => [x.url, marked.test(x.traceparent ?? '')])).toEqual([
			['https://api.shop.example/order?token=x', true],
			['https://cdn.api.shop.example/a', true],
			['https://third.example/a', false],
			['https://other.example/v2', false]
		]);
		const xhr = new Xhr();
		xhr.open('GET', 'https://api.shop.example/b');
		xhr.setRequestHeader('traceparent', 'from-app');
		xhr.send();
		const other = new Xhr();
		other.open('GET', 'https://api.shop.example/c');
		other.send();
		expect(
			headersSet
				.filter(([n]) => n === 'traceparent')
				.map(([, v]) => v === 'from-app' || marked.test(v!))
		).toEqual([true, true]);
		expect(headersSet.filter(([n]) => n === 'traceparent')).toHaveLength(2);
	});

	test('without a target, no request gets the header', () => {
		expect(targetMatches('https://api.shop.example', [])).toBe(false);
		expect(targetMatches('https://api.shop.example.evil.example/', ['api.shop.example'])).toBe(
			false
		);
		expect(targetMatches('https://x.example/a', [/x\.example/])).toBe(true);
	});
});
