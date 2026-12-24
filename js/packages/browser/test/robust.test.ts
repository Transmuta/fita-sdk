// @vitest-environment happy-dom
// What protects the site: an object of its own that cannot be read, a full or blocked `localStorage`, a page that goes
// away, an absurd timeout and a Fita that does not answer. None of this can throw in the site, hang the page or silence
// the SDK.
import { afterEach, beforeEach, describe, expect, test, vi } from 'vitest';

import { createClient } from '../src/client.ts';
import type { Fita } from '../src/types.ts';
import { boom, broken, dead, FakeFita, HOST, openPage, PUB, settled } from './helpers.ts';

let fita: FakeFita;
let client: Fita | undefined;

beforeEach(() => {
	openPage();
	fita = new FakeFita();
	window.fetch = async () => new Response('ok');
});
afterEach(async () => {
	vi.useRealTimers();
	vi.restoreAllMocks();
	await client?.close(100);
	client = undefined;
});

describe('an object from the site that throws when read', () => {
	test('only the field that cannot be read disappears, and the rest of the log, the error and the event is sent', async () => {
		client = fita.start();
		client.info('charging', broken('customer', { order: 7 }));
		client.captureError(new Error('gateway down'), broken('customer', { order: 7 }));
		client.track('purchased', broken('customer', { order: 7 }));
		await client.flush(500);
		const expected = { order: 7, customer: '[unreadable]' };
		expect(fita.logs()[0]).toMatchObject({ message: 'charging', ...expected });
		expect(fita.errors()[0]!['extra']).toEqual(expected);
		expect(fita.events('event')[0]!['properties']).toEqual(expected);
		expect(fita.warnings()).toEqual([]);
	});

	test('identify works, without the field that cannot be read, and also with null in place of the traits', async () => {
		client = fita.start();
		client.identify('u_1', broken('email', { company: 'Shop X' }));
		client.identify('u_2', null as never);
		await client.flush(500);
		expect(fita.events('identify').map((e) => [e['person_id'], e['traits']])).toEqual([
			['u_1', { company: 'Shop X' }],
			['u_2', {}]
		]);
		expect(fita.asked.at(-1)!.body).toMatchObject({ context: { id: 'u_2' } });
	});

	test('no call throws in the site, and what can be read is still sent', async () => {
		client = fita.start();
		const c = client;
		const evil = { toString: boom, toJSON: boom };
		const calls: [string, () => unknown][] = [
			['message', () => c.warn(evil as never)],
			['fields', () => c.warn('fields', dead() as never)],
			['error', () => c.captureError(dead())],
			['error message', () => c.captureError(Object.assign(new Error(), evil))],
			['event', () => c.track('e', dead() as never)],
			['user', () => c.identify(evil as never)],
			['console', () => fita.console.error(evil, dead())],
			['flag', () => c.flag(evil as never, true)]
		];
		for (const [name, call] of calls) expect(call, name).not.toThrow();
		await c.flush(500);
		expect(fita.logs().map((l) => l['message'])).toEqual([
			'[unreadable]',
			'fields',
			'[unreadable] [unreadable]'
		]);
		expect(fita.errors()).toHaveLength(2);
		expect(fita.events('event')).toHaveLength(1);
	});

	test('a beforeSend that throws something that cannot become text does not reach the site', async () => {
		client = fita.start({
			beforeSend: () => {
				throw Object.create(null);
			}
		});
		expect(() => client!.info('carries on')).not.toThrow();
		await client.flush(500);
		expect(fita.logs()[0]).toMatchObject({ message: 'carries on' });
		expect(fita.warnings()).toEqual([expect.stringContaining('[unreadable]')]);
	});

	test('an error inside the SDK becomes a warning, even when it cannot become text', () => {
		client = fita.start();
		vi.spyOn(Date.prototype, 'toISOString').mockImplementation(() => {
			throw Object.create(null);
		});
		expect(() => client!.info('x')).not.toThrow();
		expect(() => client!.info('y')).not.toThrow();
		expect(fita.warnings()).toEqual(['internal error in info, the site carries on: [unreadable]']);
	});
});

describe('a password in an object that becomes text', () => {
	const SECRET = 'must-not-leak';
	const account = { order: 7, account: { password: SECRET, access: { token: SECRET } } };

	test('is not sent through the console, neither in the log nor in the steps that go with the error', async () => {
		client = fita.start({ console: 'all' });
		fita.console.log('signing in', account);
		fita.console.warn(account);
		client.captureError(new Error('x'));
		await client.flush(500);
		expect(fita.logs()[0]!['message']).toBe(
			'signing in {"order":7,"account":{"password":"[redacted]","access":{"token":"[redacted]"}}}'
		);
		expect(JSON.stringify(fita.errors()[0]!['breadcrumbs'])).toContain('[redacted]');
		expect(fita.everything()).not.toContain(SECRET);
	});

	test('is not sent in an object thrown in place of an error, handled or not, nor in its cause', async () => {
		client = fita.start();
		client.captureError(account);
		client.captureError(new Error('login', { cause: account }));
		window.dispatchEvent(new ErrorEvent('error', { error: account }));
		window.dispatchEvent(new ErrorEvent('error', { error: { ...account } }));
		window.dispatchEvent(Object.assign(new Event('unhandledrejection'), { reason: [account] }));
		await client.flush(500);
		// the same object, captured twice, is sent once
		expect(fita.errors()).toHaveLength(4);
		expect(fita.everything()).toContain('[redacted]');
		expect(fita.everything()).not.toContain(SECRET);
	});

	test('is not sent in an object passed in place of the message; an error is sent with its message', async () => {
		client = fita.start();
		client.info(account as never);
		client.error(new TypeError('broke') as never);
		client.warn([undefined, 7] as never);
		client.warn(undefined as never);
		await client.flush(500);
		expect(fita.logs().map((l) => l['message'])).toEqual([
			'{"order":7,"account":{"password":"[redacted]","access":{"token":"[redacted]"}}}',
			'TypeError: broke',
			'[null,7]',
			'undefined'
		]);
	});

	test('is not sent in an object the site already turned into text, through any entry point', async () => {
		client = fita.start({ console: 'all', redact: ['insurance'] });
		const json = JSON.stringify({ ...account, insurance: SECRET });
		client.info(`login ${json}`, { body: json });
		fita.console.log('signing in', json);
		client.captureError(new Error(json, { cause: json }), { body: json });
		client.track(json, { body: json });
		client.identify('u1', { company: json });
		await client.flush(500);
		expect(fita.logs()).toHaveLength(2);
		expect(fita.errors()).toHaveLength(1);
		expect(fita.logs()[0]!['message']).toContain('"insurance":"[redacted]"');
		expect(fita.everything()).not.toContain(SECRET);
	});

	test('a field the site asked to hide is not sent in the text either', async () => {
		client = fita.start({ redact: ['insurance'] });
		fita.console.error({ insurance: SECRET });
		await client.flush(500);
		expect(fita.logs()[0]!['message']).toBe('{"insurance":"[redacted]"}');
	});
});

test('the same error captured twice is sent once, with the same id', async () => {
	client = fita.start();
	const error = new Error('gateway down');
	const id = client.captureError(error);
	expect(client.captureError(error)).toBe(id);
	// handled and thrown again: the browser delivers it as unhandled
	window.dispatchEvent(new ErrorEvent('error', { error }));
	// a text has no identity: each one is an error
	expect(client.captureError('went down')).not.toBe(client.captureError('went down'));
	client.captureError(new Error('gateway down'));
	await client.flush(500);
	expect(fita.errors()).toHaveLength(4);
	expect(fita.errors()[0]!['event_id']).toBe(id);
});

test("a log with 250 fields is sent with the message, the level, the time and the page, and 200 of the site's fields", async () => {
	client = fita.start();
	client.info('full', Object.fromEntries(Array.from({ length: 250 }, (_, i) => [`c${i}`, i])));
	await client.flush(500);
	const [line] = fita.logs();
	expect(line).toMatchObject({ message: 'full', level: 'info', url: location.href });
	expect(line!['dt']).toEqual(expect.any(String));
	expect(Object.keys(line!).filter((name) => /^c\d+$/.test(name))).toHaveLength(200);
});

describe('a localStorage that does not work', () => {
	const own = Object.getOwnPropertyDescriptor(window, 'localStorage')!;
	afterEach(() => Object.defineProperty(window, 'localStorage', own));
	const full = () => {
		const real = window.localStorage;
		return {
			getItem: (k: string) => real.getItem(k),
			setItem: () => {
				throw new DOMException('full', 'QuotaExceededError');
			},
			removeItem: boom
		};
	};

	test.each([
		['full', () => ({ configurable: true, value: full() })],
		['blocked', () => ({ configurable: true, get: boom })],
		['missing', () => ({ configurable: true, value: null })]
	])(
		'%s: everything is sent, with the same visit, and the exposure only once',
		async (_name, descriptor) => {
			Object.defineProperty(window, 'localStorage', descriptor() as PropertyDescriptor);
			client = fita.start();
			expect(await client.ready(500)).toBe(true);
			expect(client.flag('new-checkout', false)).toBe(true);
			expect(client.flag('new-checkout', false)).toBe(true);
			client.track('purchased');
			client.warn('log');
			await client.flush(500);
			expect(fita.events().map((e) => e['type'])).toEqual(['pageview', 'exposure', 'event']);
			expect(new Set(fita.events().map((e) => e['session_id'])).size).toBe(1);
			expect(fita.logs()).toHaveLength(1);
			expect(() => client!.consent(false)).not.toThrow();
			expect(fita.warnings()).toEqual([]);
		}
	);

	test('with garbage stored, it works as if there were nothing', async () => {
		for (const name of ['fita_visitor', 'fita_session', 'fita_flags', 'fita_exposed'])
			localStorage.setItem(name, '{"garbage');
		client = fita.start();
		await client.ready(500);
		expect(client.flag('new-checkout', false)).toBe(true);
		await client.flush(500);
		expect(fita.events('exposure')).toHaveLength(1);
	});
});

describe('after close', () => {
	test('the flag answers with what it already knows, and an exposure that was not sent still has to be counted', async () => {
		client = fita.start();
		await client.ready(500);
		await client.close(500);
		expect(client.flag('new-checkout', false)).toBe(true);
		expect(client.variant('new-checkout', 'x')).toBe('true');
		expect(client.flag('other', true)).toBe(true);
		expect(await client.ready(10)).toBe(true);

		// the next page of the same visit counts the exposure
		client = fita.start();
		await client.ready(500);
		client.flag('new-checkout', false);
		await client.flush(500);
		expect(fita.events('exposure')).toHaveLength(1);
	});

	test('without the flags, ready does not wait, and nothing else is sent or throws', async () => {
		fita.reply = () => new Promise(() => {});
		client = fita.start();
		await client.close(100);
		const before = fita.sent.length;
		expect(await client.ready(60_000)).toBe(false);
		client.info('x');
		client.track('x');
		client.identify('u_1');
		client.consent(false);
		expect(client.captureError(new Error('x'))).toBeUndefined();
		expect(await client.flush(100)).toBe(true);
		expect(await client.close()).toBe(true);
		client.init({ key: PUB });
		expect(fita.sent).toHaveLength(before);
	});

	test('a late answer with the flags does not touch the device', async () => {
		let late!: (r: Response) => void;
		fita.reply = (url) =>
			url.includes('/v1/flags')
				? new Promise((resolve) => (late = resolve))
				: Promise.resolve(new Response('{}'));
		client = fita.start();
		await client.close(100);
		late(new Response(JSON.stringify({ flags: fita.flags })));
		await settled();
		expect(localStorage.getItem('fita_flags')).toBeNull();
		expect(client.flag('new-checkout', false)).toBe(false);
	});

	test('what the site put on top stays its own, and ours only passes through', async () => {
		client = fita.start({ tracePropagationTargets: ['https://api.example/'] });
		const seen: (string | null)[] = [];
		const mine = window.fetch;
		const push = history.pushState.bind(history);
		window.fetch = (async (input: RequestInfo, init?: RequestInit) => {
			seen.push(new Headers(init?.headers).get('traceparent'));
			return mine(input, init);
		}) as typeof fetch;
		const outer = window.fetch;
		const error = fita.console.error.bind(fita.console);
		const wrapped = (...args: unknown[]) => error(...args);
		fita.console.error = wrapped;
		await client.close(100);
		expect(window.fetch).toBe(outer);
		expect(fita.console.error).toBe(wrapped);
		const before = fita.sent.length;
		await fetch('/api/x');
		fita.console.error('after');
		push({}, '', '/other');
		await settled();
		expect(fita.sent).toHaveLength(before);
		expect(fita.written.at(-1)!.args).toEqual(['after']);
	});
});

describe('timeouts and sending', () => {
	test('an endless timeout waits, instead of ending right away', async () => {
		let free!: () => void;
		const held = new Promise<void>((resolve) => (free = resolve));
		fita.answer = async () => (await held, { ok: true });
		fita.reply = async (url) => {
			await held;
			return new Response(url.includes('/v1/flags') ? JSON.stringify({ flags: {} }) : '{}');
		};
		client = fita.start();
		const answers: string[] = [];
		void client.ready(Infinity).then((v) => answers.push(`ready ${v}`));
		void client.flush(1e12).then((v) => answers.push(`flush ${v}`));
		await settled(40);
		expect(answers).toEqual([]);
		free();
		await settled(20);
		expect(answers.sort()).toEqual(['flush true', 'ready true']);
	});

	test('a timeout that is not a number does not wait', async () => {
		fita.reply = () => new Promise(() => {});
		client = fita.start();
		expect(await client.ready(NaN)).toBe(false);
		expect(await client.ready('now' as never)).toBe(false);
	});

	// the browser always refuses a `keepalive` of more than 64 KB
	test('a huge error does not silence the next ones', async () => {
		const bodies: string[] = [];
		client = createClient({
			console: fita.console,
			fetch: (async (url: string, init: RequestInit) => {
				const size = new Blob([init.body as string]).size;
				if (init.keepalive && size > 64 * 1024) throw new TypeError('Failed to fetch');
				if (url.includes('/envelope/')) bodies.push(init.body as string);
				return new Response('{}');
			}) as unknown as typeof fetch
		});
		client.init({ key: PUB, vitals: false });
		// each text fits; together, with accents (2 bytes each), they go over 64 KB
		client.captureError(new Error('huge'), { a: 'ã'.repeat(20_000), b: 'é'.repeat(20_000) });
		client.captureError(new Error('after'));
		expect(await client.flush(1000)).toBe(true);
		expect(bodies).toHaveLength(2);
		expect(bodies[1]).toContain('after');
	});

	// As the page goes away, Chromium rejects the `fetch` in flight ("Failed to fetch") right before `pagehide`, but the
	// browser still delivers a `keepalive` request: if the error went back to the queue, `pagehide` sent it a second
	// time. Fita answers only once it has written (about a second), so the error right before a click to another page
	// arrived twice.
	test('a keepalive request the page lets go of as it leaves is not sent again: the browser delivers it', async () => {
		const sent: string[] = [];
		const fail: (() => void)[] = [];
		client = createClient({
			console: fita.console,
			fetch: ((url: string, init: RequestInit) => {
				if (!url.includes('/envelope/'))
					return Promise.resolve(new Response(url.includes('/v1/flags') ? '{"flags":{}}' : '{}'));
				sent.push(init.keepalive === true ? 'keepalive' : 'plain');
				return new Promise((_resolve, reject) =>
					fail.push(() => reject(new TypeError('Failed to fetch')))
				);
			}) as unknown as typeof fetch
		});
		client.init({ key: PUB, vitals: false, pageviews: false, console: false });
		client.captureError(new Error('right before leaving'));
		await vi.waitFor(() => expect(sent).toEqual(['keepalive']));
		// the page goes away: the rejection, then `pagehide`, in the same task
		fail.shift()!();
		for (let i = 0; i < 10; i++) await Promise.resolve();
		window.dispatchEvent(new Event('pagehide'));
		expect(sent).toEqual(['keepalive']);
	});

	test('a keepalive request that fails while the page stays is tried again', async () => {
		vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'Date'] });
		const sent: string[] = [];
		let calls = 0;
		client = createClient({
			console: fita.console,
			fetch: (async (url: string) => {
				if (!url.includes('/envelope/'))
					return new Response(url.includes('/v1/flags') ? '{"flags":{}}' : '{}');
				sent.push(url);
				if (++calls === 1) throw new TypeError('Failed to fetch');
				return new Response('{}');
			}) as unknown as typeof fetch
		});
		client.init({ key: PUB, vitals: false, pageviews: false, console: false });
		client.captureError(new Error('offline for a moment'));
		await vi.advanceTimersByTimeAsync(1500);
		expect(sent).toHaveLength(2);
	});

	test('a page that goes away sends everything right away; if it comes back and the request failed, it is retried', async () => {
		vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'Date'] });
		client = fita.start({ console: false, vitals: false });
		client.track('purchased');
		client.warn('log');
		client.captureError(new Error('error'));
		fita.answer = () => ({ ok: false, retry: true });
		Object.defineProperty(document, 'visibilityState', { configurable: true, value: 'hidden' });
		document.dispatchEvent(new Event('visibilitychange'));
		Reflect.deleteProperty(document, 'visibilityState');
		// in the same instant: no timer has run
		expect(fita.sent.map((r) => r.url)).toEqual(
			['/api/1/envelope/', '/v1/events', '/v1/logs'].map((path) => HOST + path)
		);
		fita.answer = () => ({ ok: true });
		await vi.advanceTimersByTimeAsync(1500);
		expect(fita.sent).toHaveLength(6);
		expect(await client.flush(0)).toBe(true);
	});

	test('with Fita down, the queue has a limit, and the error is still sent when it comes back', async () => {
		fita.answer = () => ({ ok: false, retry: true });
		client = fita.start({ console: false });
		for (let i = 0; i < 60; i++) client.info('x'.repeat(30_000));
		client.captureError(new Error('the one that matters'));
		expect(await client.flush(50)).toBe(false);
		fita.sent = [];
		fita.answer = () => ({ ok: true });
		expect(await client.flush(1000)).toBe(true);
		expect(fita.logs().length).toBeLessThan(40);
		expect(fita.errors()).toHaveLength(1);
	});

	test('a rejection is warned about once, and rejected traces stop being measured', async () => {
		fita.settings = { traces: { sample_rate: 1 } };
		fita.answer = (r) =>
			r.url.includes('/v1/traces')
				? { ok: false, retry: false, status: 403, code: 'x' }
				: r.url.includes('/v1/events')
					? { ok: false, retry: false, status: 402, code: 'no_plan' }
					: { ok: true };
		client = fita.start();
		await settled();
		await fetch('/api/a');
		client.track('a');
		await client.flush(500);
		await fetch('/api/b');
		client.track('b');
		await client.flush(500);
		expect(fita.sent.filter((r) => r.url.includes('/v1/traces'))).toHaveLength(1);
		expect(fita.warnings()).toEqual(['events: rejected (402 no_plan).']);
	});
});

describe('flags', () => {
	test('the name of a property every object has is not a flag', async () => {
		client = fita.start();
		await client.ready(500);
		expect(client.flag('constructor', true)).toBe(true);
		expect(client.variant('toString', 'default')).toBe('default');
	});

	test('the stored ones apply right away, on the next page, for up to 24 h and only for the same user', async () => {
		client = fita.start();
		await client.ready(500);
		await client.close(100);
		fita.reply = () => new Promise(() => {});
		client = fita.start();
		expect(client.flag('new-checkout', false)).toBe(true);
		client.identify('u_1');
		expect(await client.ready(20)).toBe(false);
		await client.close(100);

		const saved = JSON.parse(localStorage.getItem('fita_flags')!) as object;
		localStorage.setItem(
			'fita_flags',
			JSON.stringify({ ...saved, at: Date.now() - 25 * 3600_000 })
		);
		client = fita.start();
		expect(client.flag('new-checkout', false)).toBe(false);
	});

	test('a rejection warns and stays on the fallback, and a malformed answer takes nothing down', async () => {
		fita.reply = async () => new Response('{}', { status: 403 });
		client = fita.start();
		expect(await client.ready(30)).toBe(false);
		expect(fita.warnings()).toEqual([expect.stringContaining('the flags were rejected (403)')]);
		await client.close(100);

		fita.reply = undefined;
		fita.flags = { a: null, b: 'x', c: { variant: 7 }, d: { variant: 'blue' } };
		client = fita.start();
		expect(await client.ready(500)).toBe(true);
		expect(['a', 'b', 'c', 'd'].map((name) => client!.variant(name, '-'))).toEqual([
			'-',
			'-',
			'-',
			'blue'
		]);
	});

	test('in development, not even identify asks Fita', async () => {
		client = fita.start({ env: 'development', replay: { name: 'replay', start: boom } });
		client.identify('u_1');
		await settled();
		expect(fita.asked).toEqual([]);
		expect(fita.sent).toEqual([]);
	});
});

describe("the site's requests", () => {
	let calls: { input: unknown; init: RequestInit | undefined }[];
	beforeEach(() => {
		calls = [];
		window.fetch = async (input: unknown, init?: RequestInit) => {
			calls.push({ input, init });
			return new Response('ok');
		};
	});
	const traceparent = (i: number) => new Headers(calls[i]?.init?.headers).get('traceparent');

	test('a Request in place of the options arrives whole: the method and the body are its own', async () => {
		client = fita.start();
		const options = new Request('https://shop.example/api/order', { method: 'POST', body: 'x' });
		await fetch('/api/order', options);
		expect(calls[0]!.init).toBe(options);
	});

	test('location, URL and Request go to the site itself, and the URL in the step is the right one', async () => {
		client = fita.start();
		await fetch(location as unknown as string);
		await fetch(new URL('/api/a', location.href));
		await fetch(new Request('https://shop.example/api/b', { method: 'PUT' }));
		expect([0, 1, 2].map((i) => traceparent(i) !== null)).toEqual([true, true, true]);
		client.captureError(new Error('x'));
		await client.flush(500);
		const crumbs = (fita.errors()[0]!['breadcrumbs'].values as { data: object }[]).slice(1);
		expect(crumbs.map((c) => c.data)).toEqual([
			{ method: 'GET', url: '/cart', status_code: 200 },
			{ method: 'GET', url: '/api/a', status_code: 200 },
			{ method: 'PUT', url: '/api/b', status_code: 200 }
		]);
	});

	test('a traceparent the site already set stays, in fetch and in XMLHttpRequest', async () => {
		const set: [string, string][] = [];
		const proto = XMLHttpRequest.prototype;
		vi.spyOn(proto, 'setRequestHeader').mockImplementation((k, v) => void set.push([k, v]));
		vi.spyOn(proto, 'send').mockImplementation(() => {});
		client = fita.start();
		await fetch('/api/a', { headers: { traceparent: 'from-site' } });
		expect(traceparent(0)).toBe('from-site');
		const own = new XMLHttpRequest();
		own.open('GET', '/api/a');
		own.setRequestHeader('Traceparent', 'from-site');
		own.send();
		expect(set).toEqual([['Traceparent', 'from-site']]);
		const other = new XMLHttpRequest();
		other.open('GET', '/api/b');
		other.send();
		expect(set[1]![1]).toMatch(/^00-[0-9a-f]{32}-f17af17a[0-9a-f]{8}-01$/);
	});

	test('an expression with g works on every request, and an invalid target does not bring the request down', async () => {
		client = fita.start({ tracePropagationTargets: [/api\.example/g, 7 as never] });
		for (let i = 0; i < 4; i++) await fetch('https://api.example/x');
		expect([0, 1, 2, 3].map((i) => traceparent(i) !== null)).toEqual([true, true, true, true]);
		await fetch('https://other.example/x');
		expect(traceparent(4)).toBeNull();
	});

	test('what is not a URL goes out as it came', async () => {
		client = fita.start();
		await fetch('http://[');
		await fetch(null as never);
		expect(calls.map((c) => [c.input, c.init])).toEqual([
			['http://[', undefined],
			[null, undefined]
		]);
	});
});
