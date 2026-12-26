// @vitest-environment happy-dom
// What the SDK picks up by itself on the page: Web Vitals and the breadcrumb trail (with the clicks) that goes
// with the error; and the options: sessionSampleRate, logLevel, development, region, batch and the exposure once
// per visit.
import { afterEach, beforeEach, describe, expect, test, vi } from 'vitest';

import type { Request as Sent, SendResult } from '../../shared/src/transport.ts';
import { createClient } from '../src/client.ts';
import type { Fita, Options } from '../src/types.ts';

const PUB = 'fita_br_pub_test1234567890';
const HOST = 'https://in-br.fita.sh';

let client: Fita;
let sent: Sent[];
let warnings: string[];
let printed: string[];
let answer: (req: Sent) => SendResult;

function fakeConsole(): Console {
	const keep =
		(into: string[]) =>
		(...args: unknown[]) =>
			into.push(args.map((a) => (typeof a === 'string' ? a : JSON.stringify(a))).join(' '));
	return {
		debug: keep(printed),
		log: keep(printed),
		info: keep(printed),
		warn: keep(warnings),
		error: keep(printed)
	} as unknown as Console;
}

function start(o: Partial<Options> = {}, console = fakeConsole()): Fita {
	client = createClient({
		console,
		transport: async (req) => {
			sent.push(req);
			return answer(req);
		},
		fetch: (async () =>
			new Response(
				JSON.stringify({ flags: { 'new-checkout': { variant: 'on', value: 'true' } } })
			)) as unknown as typeof fetch
	});
	client.init({ key: PUB, ...o });
	return client;
}

const bodies = (path: string) =>
	sent
		.filter((r) => r.url === `${HOST}${path}`)
		.flatMap((r) => JSON.parse(r.body) as Record<string, any>[]);
const errorEvents = () =>
	sent
		.filter((r) => r.url === `${HOST}/api/1/envelope/`)
		.map((r) => JSON.parse(r.body.split('\n')[2]!) as Record<string, any>);

// a fake PerformanceObserver: the test delivers the measurements, as the browser would
type FakeEntry = Record<string, unknown> & { entryType: string };
let observers: { type: string; cb: (list: { getEntries(): FakeEntry[] }) => void }[];
function deliver(entries: FakeEntry[]): void {
	for (const o of observers)
		o.cb({ getEntries: () => entries.filter((e) => e.entryType === o.type) });
}

beforeEach(() => {
	(window as unknown as { happyDOM: { setURL(url: string): void } }).happyDOM.setURL(
		'https://shop.example/cart'
	);
	localStorage.clear();
	document.body.innerHTML = '';
	sent = [];
	warnings = [];
	printed = [];
	answer = () => ({ ok: true });
	observers = [];
	window.fetch = async () => new Response('ok', { status: 201 });
});

afterEach(async () => {
	await client?.close(200);
});

describe('Web Vitals', () => {
	const before = {
		observer: (globalThis as unknown as { PerformanceObserver: unknown }).PerformanceObserver,
		entries: performance.getEntriesByType.bind(performance)
	};
	afterEach(() => {
		(globalThis as unknown as { PerformanceObserver: unknown }).PerformanceObserver =
			before.observer;
		performance.getEntriesByType = before.entries;
	});

	beforeEach(() => {
		class FakeObserver {
			static supportedEntryTypes = [
				'paint',
				'largest-contentful-paint',
				'layout-shift',
				'event',
				'first-input'
			];
			private readonly cb: (list: { getEntries(): FakeEntry[] }) => void;
			constructor(cb: (list: { getEntries(): FakeEntry[] }) => void) {
				this.cb = cb;
			}
			observe(options: { type: string }) {
				observers.push({ type: options.type, cb: this.cb });
			}
			takeRecords() {
				return [];
			}
			disconnect() {}
		}
		(globalThis as unknown as { PerformanceObserver: unknown }).PerformanceObserver = FakeObserver;
		performance.getEntriesByType = ((type: string) =>
			type === 'navigation'
				? [{ responseStart: 180.4, activationStart: 0 }]
				: []) as unknown as typeof performance.getEntriesByType;
	});

	test('measured with PerformanceObserver, sent once when the page goes away', async () => {
		start();
		deliver([
			{ entryType: 'paint', name: 'first-contentful-paint', startTime: 410.2 },
			{ entryType: 'largest-contentful-paint', startTime: 900, renderTime: 950.6 },
			{ entryType: 'largest-contentful-paint', startTime: 1200, renderTime: 1240 },
			{ entryType: 'layout-shift', startTime: 100, value: 0.05, hadRecentInput: false },
			{ entryType: 'layout-shift', startTime: 500, value: 0.05, hadRecentInput: false },
			{ entryType: 'layout-shift', startTime: 600, value: 0.5, hadRecentInput: true },
			{ entryType: 'layout-shift', startTime: 3000, value: 0.02, hadRecentInput: false },
			{ entryType: 'event', interactionId: 1, duration: 80 },
			{ entryType: 'event', interactionId: 1, duration: 120 },
			{ entryType: 'event', interactionId: 2, duration: 300 },
			{ entryType: 'event', interactionId: 0, duration: 900 }
		]);
		window.dispatchEvent(new Event('pagehide'));
		window.dispatchEvent(new Event('pagehide'));
		await client.flush(1000);
		const vitals = bodies('/v1/events').filter((e) => e['type'] === 'vitals');
		expect(vitals).toHaveLength(1);
		expect(vitals[0]).toMatchObject({
			url: 'https://shop.example/cart',
			vitals: { ttfb: 180, fcp: 410, lcp: 1240, cls: 0.1, inp: 300 }
		});
	});

	test('LCP stops at the first interaction', async () => {
		start();
		deliver([{ entryType: 'largest-contentful-paint', startTime: 700, renderTime: 700 }]);
		window.dispatchEvent(new Event('keydown'));
		deliver([{ entryType: 'largest-contentful-paint', startTime: 5000, renderTime: 5000 }]);
		await client.close(500);
		expect(bodies('/v1/events').find((e) => e['type'] === 'vitals')!['vitals']['lcp']).toBe(700);
	});

	test('with many interactions, INP is the slowest one leaving out one in every 50, from the 10 slowest', async () => {
		start();
		const event = (id: number, duration: number) => ({
			entryType: 'event',
			interactionId: id,
			duration
		});
		for (let id = 1; id <= 60; id++) deliver([event(id, id * 10)]);
		// the same interaction has several events, and the longest one applies
		deliver([event(60, 5)]);
		await client.close(500);
		expect(bodies('/v1/events').find((e) => e['type'] === 'vitals')!['vitals']['inp']).toBe(590);
	});

	test('a browser that cannot measure sends only what it has, and nothing throws', async () => {
		const observer = (
			globalThis as unknown as { PerformanceObserver: { supportedEntryTypes: string[] } }
		).PerformanceObserver;
		observer.supportedEntryTypes = ['paint'];
		performance.getEntriesByType = () => {
			throw new Error('not implemented');
		};
		start();
		deliver([{ entryType: 'paint', name: 'first-contentful-paint', startTime: 100 }]);
		(globalThis as unknown as { PerformanceObserver: unknown }).PerformanceObserver = undefined;
		await client.close(500);
		expect(bodies('/v1/events').find((e) => e['type'] === 'vitals')!['vitals']).toEqual({
			fcp: 100
		});
	});

	test('vitals: false measures nothing', async () => {
		start({ vitals: false });
		expect(observers).toHaveLength(0);
		await client.close(200);
		expect(bodies('/v1/events').filter((e) => e['type'] === 'vitals')).toEqual([]);
	});
});

describe('clicks', () => {
	test("go only in the error's trail: the text and the destination without the query, never what was typed, and no event", async () => {
		document.body.innerHTML = `
			<button id="buy"><span>Buy   now</span></button>
			<a id="help" href="/help?email=ana@example.com#top">Help</a>
			<a id="outside" href="https://other.example/x?token=1">Another site</a>
			<input id="field" type="text" value="typed by the user">
			<input id="send" type="submit" value="Send order">
			<div data-fita-block><button id="blocked">Card 4111</button></div>`;
		start();
		for (const id of ['buy', 'help', 'outside', 'field', 'send', 'blocked'])
			document.getElementById(id)!.click();
		client.captureError(new Error('after the clicks'));
		await client.flush(1000);
		// where people click comes from the replays: a click does not become an event
		expect(bodies('/v1/events').filter((e) => e['type'] === 'event')).toEqual([]);
		const crumbs = (errorEvents()[0]!['breadcrumbs']['values'] as Record<string, any>[]).filter(
			(c) => c['category'] === 'ui.click'
		);
		expect(crumbs.map((c) => [c['message'], c['data']])).toEqual([
			['button "Buy now"', undefined],
			['a "Help"', { href: '/help' }],
			['a "Another site"', { href: 'https://other.example/x' }],
			['input "Send order"', undefined]
		]);
		expect(JSON.stringify(sent)).not.toContain('typed');
		expect(JSON.stringify(sent)).not.toContain('4111');
		expect(JSON.stringify(sent)).not.toContain('ana@example.com');
	});
});

describe('the breadcrumb trail', () => {
	test('the error carries the last steps: page, click, console and request with its status', async () => {
		document.body.innerHTML = '<button id="shipping">Calculate shipping</button>';
		const console = fakeConsole();
		start({}, console);
		document.getElementById('shipping')!.click();
		console.log('calculating', { zip: '01001-000' });
		await fetch('/api/shipping?zip=01001000&token=must-not-leak', { method: 'post' });
		history.pushState({}, '', '/payment?coupon=X');
		await Promise.resolve();
		client.captureError(new Error('shipping down'));
		await client.flush(1000);
		const [event] = errorEvents();
		const crumbs = event!['breadcrumbs']['values'] as Record<string, any>[];
		expect(crumbs.map((c) => c['category'])).toEqual([
			'navigation',
			'ui.click',
			'console',
			'fetch',
			'navigation'
		]);
		expect(crumbs[1]).toMatchObject({ message: 'button "Calculate shipping"' });
		expect(crumbs[2]).toMatchObject({ level: 'info' });
		expect(crumbs[3]).toMatchObject({
			type: 'http',
			data: { method: 'POST', url: '/api/shipping', status_code: 201 }
		});
		expect(crumbs[4]).toMatchObject({ data: { from: '/cart', to: '/payment' } });
		expect(typeof crumbs[0]!['timestamp']).toBe('number');
		expect(JSON.stringify(event)).not.toContain('must-not-leak');
		expect(JSON.stringify(crumbs)).not.toContain('coupon');
		// the SDK's own requests do not go in
		expect(JSON.stringify(crumbs)).not.toContain('fita.sh');
	});

	test('a secret in the path stays out: the webhook host whole, and a token segment on the site', async () => {
		start({});
		await fetch('https://hooks.slack.com/services/T0000/B0000/XXXXslackWEBHOOKsecret', {
			method: 'post'
		});
		await fetch('/reset-password/7f9c2ba4e88f827d6162/ana@example.com');
		await fetch('/orders/42/items');
		client.captureError(new Error('x'));
		await client.flush(1000);
		const crumbs = errorEvents()[0]!['breadcrumbs']['values'] as Record<string, any>[];
		const urls = crumbs.filter((c) => c['category'] === 'fetch').map((c) => c['data']['url']);
		expect(urls).toEqual([
			'https://hooks.slack.com/[redacted]',
			'/reset-password/[redacted]/[redacted]',
			'/orders/42/items'
		]);
		expect(JSON.stringify(crumbs)).not.toContain('secret');
		expect(JSON.stringify(crumbs)).not.toContain('ana@');
	});

	test('keeps only the last 100, and a failing request still fails for the site', async () => {
		const console = fakeConsole();
		start({}, console);
		for (let i = 0; i < 150; i++) console.warn(`step ${i}`);
		window.fetch = async () => {
			throw new TypeError('network down');
		};
		await client.close(200);
		start({}, console);
		await expect(fetch('/api/x')).rejects.toThrow('network down');
		for (let i = 0; i < 150; i++) console.warn(`step ${i}`);
		client.captureError(new Error('x'));
		await client.flush(1000);
		const crumbs = errorEvents().at(-1)!['breadcrumbs']['values'] as Record<string, any>[];
		expect(crumbs).toHaveLength(100);
		expect(crumbs.at(-1)).toMatchObject({ message: 'step 149', level: 'warning' });
	});

	test('breadcrumbs: false sends the error without a trail', async () => {
		start({ breadcrumbs: false });
		client.captureError(new Error('x'));
		await client.flush(1000);
		expect(errorEvents()[0]).not.toHaveProperty('breadcrumbs');
	});
});

describe('the options', () => {
	test('sessionSampleRate 0: nothing from Analytics, but the user, the exposure, errors and logs are sent', async () => {
		start({ sessionSampleRate: 0 });
		await client.ready(1000);
		client.track('purchased');
		client.identify('u1');
		await client.ready(1000);
		client.flag('new-checkout', false);
		client.warn('log');
		client.captureError(new Error('error'));
		await client.flush(1000);
		expect(bodies('/v1/events').map((e) => e['type'])).toEqual(['identify', 'exposure']);
		expect(bodies('/v1/logs')).toHaveLength(1);
		expect(errorEvents()).toHaveLength(1);
	});

	test('sessionSampleRate: the whole visit gets the same answer, and the fraction matches', async () => {
		let kept = 0;
		for (let i = 0; i < 200; i++) {
			localStorage.clear();
			sent = [];
			start({ sessionSampleRate: 0.25, vitals: false });
			client.track('a');
			await client.close(200);
			const types = bodies('/v1/events')
				.map((e) => e['type'])
				.sort((a, b) => (a === 'pageview' ? -1 : b === 'pageview' ? 1 : 0));
			// the page view and the event of the same visit: both, or neither
			expect([[], ['pageview', 'event']]).toContainEqual(types);
			if (types.length) kept++;
		}
		expect(kept).toBeGreaterThan(25);
		expect(kept).toBeLessThan(80);
	});

	test('logLevel: debug is not sent in production, and is sent with logLevel debug', async () => {
		start();
		client.debug('stays');
		client.info('goes');
		await client.close(1000);
		sent = [];
		start({ logLevel: 'debug' });
		client.debug('goes too');
		await client.flush(1000);
		expect(bodies('/v1/logs').map((l) => l['message'])).toEqual(['goes too']);
	});

	test('env development: writes what it would send to the console, and sends nothing', async () => {
		start({ env: 'development' });
		client.track('purchased');
		client.warn('careful');
		client.captureError(new Error('broke'));
		expect(await client.ready(50)).toBe(false);
		await client.flush(500);
		expect(sent).toEqual([]);
		expect(printed.filter((p) => p.includes('(development, not sent)')).length).toBe(4);
	});

	test("region different from the key's: the key's applies, with a warning", async () => {
		start({ region: 'de' });
		client.track('x');
		await client.flush(1000);
		expect(warnings.join()).toContain("the key is from br: using the key's");
		expect(sent.every((r) => r.url.startsWith(HOST))).toBe(true);
	});

	test('batch: the maximum number of items sends before the interval, and a value out of range becomes the limit', async () => {
		start({ batch: { intervalMs: 60_000, maxItems: 2, maxBytes: 1024 * 1024 } });
		expect(warnings.join()).toContain('batch.maxBytes goes from 1024 to 61440');
		client.track('a');
		await new Promise((r) => setTimeout(r, 50));
		expect(bodies('/v1/events')).toHaveLength(2);
	});

	test('the burst cap: what is over it is dropped, and said once', async () => {
		start({ burst: { max: 3, periodMs: 60_000 }, logLevel: 'info' });
		for (let i = 0; i < 10; i++) client.info(`line ${i}`);
		client.error('an error is not buried');
		await client.flush(1000);
		expect(bodies('/v1/logs').map((l) => l['message'])).toEqual([
			'line 0',
			'line 1',
			'line 2',
			'an error is not buried',
			'fita: 7 logs dropped by the burst cap'
		]);
	});

	test('ignoreErrors: the ones that match have no id and are not sent', async () => {
		start({ ignoreErrors: ['Network request failed', /^AbortError/] });
		expect(client.captureError(new Error('Network request failed'))).toBeUndefined();
		expect(client.captureError(new Error('the order has no total'))).toMatch(/^[0-9a-f]{32}$/);
		await client.flush(1000);
		expect(sent.filter((r) => r.url.endsWith('/envelope/'))).toHaveLength(1);
	});

	test('with nobody signed in, identify sends nothing; an error in place of the fields goes whole', async () => {
		start();
		for (const id of [undefined, null, 'undefined', NaN, '']) client.identify(id as never);
		client.error('failed', new Error('gateway down', { cause: new Error('timeout') }));
		await client.flush(1000);
		expect(bodies('/v1/events').filter((e) => e['type'] === 'identify')).toEqual([]);
		expect(bodies('/v1/logs').find((l) => l['message'] === 'failed')).toMatchObject({
			error: { message: 'gateway down', cause: { message: 'timeout' } }
		});
	});

	test('a flag whose answer changed since the page was rendered counts in the new variant too', async () => {
		start({ bootstrap: { flags: { 'new-checkout': { variant: 'off', value: '' } } } });
		expect(client.flag('new-checkout', false)).toBe(false);
		await vi.waitFor(() => expect(client.flag('new-checkout', false)).toBe(true));
		await client.flush(1000);
		expect(
			bodies('/v1/events')
				.filter((e) => e['type'] === 'exposure')
				.map((e) => e['variant'])
		).toEqual(['off', 'on']);
	});

	test('the exposure is sent once per flag per visit, even after the page changes', async () => {
		start();
		await client.ready(1000);
		client.flag('new-checkout', false);
		await client.close(1000);
		// the new page, in the same visit
		start();
		await client.ready(1000);
		client.flag('new-checkout', false);
		await client.flush(1000);
		expect(bodies('/v1/events').filter((e) => e['type'] === 'exposure')).toHaveLength(1);
		// the new visit (30 min with nothing) exposes again
		await client.close(500);
		const visit = JSON.parse(localStorage.getItem('fita_session')!);
		localStorage.setItem('fita_session', JSON.stringify({ ...visit, last: 0 }));
		start();
		await client.ready(1000);
		client.flag('new-checkout', false);
		await client.flush(1000);
		expect(bodies('/v1/events').filter((e) => e['type'] === 'exposure')).toHaveLength(2);
	});
});
