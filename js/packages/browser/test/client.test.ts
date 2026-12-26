// @vitest-environment happy-dom
import { afterEach, beforeEach, describe, expect, test, vi } from 'vitest';

import type { Request as Sent, SendResult } from '../../shared/src/transport.ts';
import { createClient } from '../src/client.ts';
import type { Fita, Options } from '../src/types.ts';

const PUB = 'fita_br_pub_test1234567890';
const HOST = 'https://in-br.fita.sh';

let client: Fita;
let sent: Sent[];
let warnings: string[];
let errorsOut: string[];
let flagAsks: Record<string, unknown>[];
let siteCalls: { url: string; traceparent: string | null }[];
let answer: (req: Sent) => SendResult;
let flagAnswer: Record<string, { variant: string; value: string }>;

function fakeConsole(): Console {
	const keep =
		(into: string[]) =>
		(...args: unknown[]) =>
			into.push(args.map(String).join(' '));
	return {
		debug: keep([]),
		log: keep([]),
		info: keep([]),
		warn: keep(warnings),
		error: keep(errorsOut)
	} as unknown as Console;
}

function start(o: Partial<Options> = {}, console = fakeConsole()): Fita {
	client = createClient({
		console,
		transport: async (req) => {
			sent.push(req);
			return answer(req);
		},
		fetch: (async (url: string, init: RequestInit) => {
			// Fita's settings: nobody chose anything
			if (url.startsWith(`${HOST}/v1/browser`)) return new Response('{}');
			flagAsks.push(JSON.parse(init.body as string) as Record<string, unknown>);
			return new Response(JSON.stringify({ flags: flagAnswer }), { status: 200 });
		}) as unknown as typeof fetch
	});
	client.init({ key: PUB, ...o });
	return client;
}

const settled = () => new Promise((resolve) => setTimeout(resolve, 10));
const bodies = (path: string) =>
	sent
		.filter((r) => r.url === `${HOST}${path}`)
		.flatMap((r) => JSON.parse(r.body) as Record<string, unknown>[]);

beforeEach(() => {
	(window as unknown as { happyDOM: { setURL(url: string): void } }).happyDOM.setURL(
		'https://shop.example/cart'
	);
	localStorage.clear();
	sent = [];
	warnings = [];
	errorsOut = [];
	flagAsks = [];
	siteCalls = [];
	answer = () => ({ ok: true });
	flagAnswer = { 'new-checkout': { variant: 'on', value: 'true' } };
	window.fetch = async (input: RequestInfo | URL, init?: RequestInit) => {
		const url = typeof input === 'string' ? input : input instanceof URL ? input.href : input.url;
		siteCalls.push({ url, traceparent: new Headers(init?.headers).get('traceparent') });
		return new Response('ok');
	};
});

afterEach(async () => {
	vi.unstubAllGlobals();
	await client?.close(200);
});

describe('the key', () => {
	test('the secret one is rejected with a loud warning, and nothing is sent', async () => {
		start({ key: 'fita_br_sec_test1234567890' });
		client.track('purchased');
		await client.flush(200);
		expect(errorsOut.join()).toContain('SECRET key');
		expect(sent).toEqual([]);
		expect(flagAsks).toEqual([]);
	});
});

describe('Analytics and consent', () => {
	test('measures the page right away, with the device and the visit stored', async () => {
		start();
		client.track('purchased', { revenue: 129.9 });
		await client.flush(1000);
		// the page view waits for Fita's answer (gate.ts), with the time it was read: the order is the time's
		const events = bodies('/v1/events');
		expect(events.map((e) => e['type']).sort()).toEqual(['event', 'pageview']);
		const view = events.find((e) => e['type'] === 'pageview')!;
		const event = events.find((e) => e['type'] === 'event')!;
		expect(String(view['dt']) <= String(event['dt'])).toBe(true);
		expect(view).toMatchObject({ url: 'https://shop.example/cart', env: 'production' });
		expect(view['visitor_id']).toBe(JSON.parse(localStorage.getItem('fita_visitor')!));
	});

	test('consent pending: no Analytics and nothing on the device until consent(true)', async () => {
		start({ consent: 'pending' });
		client.track('purchased');
		client.identify('u1');
		await client.flush(500);
		expect(bodies('/v1/events')).toEqual([]);
		expect(localStorage.length).toBe(0);

		client.consent(true);
		client.track('after');
		await client.flush(1000);
		expect(bodies('/v1/events').map((e) => e['type'])).toEqual(['pageview', 'event']);
		expect(localStorage.getItem('fita_visitor')).not.toBeNull();
	});

	test('without consent, the log and the error are sent without naming the user, even with identify', async () => {
		start({ consent: 'pending' });
		client.identify('u1', { email: 'ana@example.com' });
		client.warn('before');
		client.captureError(new Error('before'));
		await client.flush(500);
		const before = JSON.stringify(sent.map((r) => r.body));
		expect(before).toContain('before');
		expect(before).not.toContain('u1');

		client.consent(true);
		client.warn('after');
		await client.flush(500);
		expect(bodies('/v1/logs').at(-1)).toMatchObject({ message: 'after', user_id: 'u1' });
	});

	test('the properties decide the flags, and only those in keepProperties are kept', async () => {
		start({ keepProperties: ['plan'] });
		const contexts = () => flagAsks.map((a) => a['context']);
		client.identify('u1', { properties: { plan: 'free', phone: '+55' } });
		client.identify('u1', { properties: { plan: 'free', phone: '+55' } });
		client.identify('u1', { properties: { plan: 'pro', phone: '+55' } });
		await client.flush(1000);
		// one question for the device, and one each time what decides the flags changes
		expect(contexts().slice(1)).toEqual([
			{ id: 'u1', properties: { plan: 'free', phone: '+55' } },
			{ id: 'u1', properties: { plan: 'pro', phone: '+55' } }
		]);
		const kept = bodies('/v1/events').filter((e) => e['type'] === 'identify');
		expect(kept.map((e) => e['traits'])).toEqual([
			{ properties: { plan: 'free' } },
			{ properties: { plan: 'free' } },
			{ properties: { plan: 'pro' } }
		]);
	});

	test('consent(false) deletes what was left on the device', () => {
		start();
		expect(localStorage.getItem('fita_visitor')).not.toBeNull();
		client.consent(false);
		expect(localStorage.getItem('fita_visitor')).toBeNull();
	});

	test('an SPA page change counts as a page view', async () => {
		start();
		history.pushState({}, '', '/payment');
		await Promise.resolve();
		await client.flush(1000);
		expect(
			bodies('/v1/events')
				.filter((e) => e['type'] === 'pageview')
				.map((e) => e['url'])
		).toEqual(['https://shop.example/cart', 'https://shop.example/payment']);
	});
});

describe('session replay', () => {
	function fakeReplay() {
		const calls: string[] = [];
		const integration = {
			name: 'replay' as const,
			start: (ctx: { visit: { sessionId: string }; personId: string | null }) => {
				calls.push(`start ${ctx.personId ?? '-'}`);
				return {
					identify: (id: string) => calls.push(`identify ${id}`),
					navigate: () => calls.push('navigate'),
					stop: (discard: boolean) => calls.push(`stop ${discard ? 'discard' : 'send'}`),
					flush: () => calls.push('flush')
				};
			}
		};
		return { calls, integration };
	}

	test('starts with consent, gets the user and the page change, and on close stops and sends', async () => {
		const { calls, integration } = fakeReplay();
		start({ replay: integration });
		// the recording waits for Fita to say how much to record
		expect(calls).toEqual([]);
		await settled();
		client.identify('u1');
		history.pushState({}, '', '/payment');
		await Promise.resolve();
		await client.close(200);
		expect(calls).toEqual(['start -', 'identify u1', 'navigate', 'stop send']);
	});

	test("gets the site's redact option: what disappears from the log disappears from the video", async () => {
		let redact: unknown;
		const { integration } = fakeReplay();
		const option = { fields: ['insurance'], patterns: false };
		start({
			redact: option,
			replay: {
				...integration,
				start: (ctx) => ((redact = ctx.redact), integration.start(ctx))
			}
		});
		await settled();
		expect(redact).toBe(option);
	});

	test('with consent pending, it only starts at consent(true), and at consent(false) stops and discards', async () => {
		const { calls, integration } = fakeReplay();
		start({ consent: 'pending', replay: integration });
		await settled();
		expect(calls).toEqual([]);
		client.consent(true);
		client.consent(false);
		expect(calls).toEqual(['start -', 'stop discard']);
	});

	test('a recording that throws does not take the site down', () => {
		start({
			replay: {
				name: 'replay',
				start: () => {
					throw new Error('broke');
				}
			}
		});
		expect(() => client.identify('u1')).not.toThrow();
	});
});

describe('flags', () => {
	test('answer right away: the fallback before, the variant after, and the exposure once', async () => {
		start();
		expect(await client.ready(1000)).toBe(true);
		expect(client.flag('new-checkout', false)).toBe(true);
		expect(client.flag('new-checkout', false)).toBe(true);
		expect(client.flag('server-only', false)).toBe(false);
		client.warn('after the flag');
		await client.flush(1000);
		const exposures = bodies('/v1/events').filter((e) => e['type'] === 'exposure');
		expect(exposures).toHaveLength(1);
		expect(exposures[0]).toMatchObject({ flag: 'new-checkout', variant: 'on' });
		expect(bodies('/v1/logs')[0]).toMatchObject({ 'flag.new-checkout': 'on' });
	});

	test('with Fita down, ready says false at the timeout and the flag stays on the fallback', async () => {
		client = createClient({
			console: fakeConsole(),
			transport: async () => ({ ok: true }),
			fetch: (async () => {
				throw new TypeError('network down');
			}) as unknown as typeof fetch
		});
		client.init({ key: PUB });
		expect(await client.ready(100)).toBe(false);
		expect(client.flag('new-checkout', true)).toBe(true);
	});

	test("bootstrap: the server's answers apply on the first paint, before Fita answers, and Fita's replace them", async () => {
		let arrive: (() => void) | undefined;
		client = createClient({
			console: fakeConsole(),
			transport: async () => ({ ok: true }),
			fetch: (async (url: string) => {
				if (url.startsWith(`${HOST}/v1/browser`)) return new Response('{}');
				return new Promise<Response>((resolve) => {
					arrive = () =>
						resolve(
							new Response(
								JSON.stringify({ flags: { 'new-checkout': { variant: 'off', value: 'false' } } })
							)
						);
				});
			}) as unknown as typeof fetch
		});
		client.init({
			key: PUB,
			bootstrap: {
				flags: {
					'new-checkout': { variant: 'on', value: 'true' },
					broken: { variant: 7 } as never
				}
			}
		});
		expect(client.flag('new-checkout', false)).toBe(true);
		expect(client.variant('broken', 'fallback')).toBe('fallback');
		expect(await client.ready(10)).toBe(true);
		arrive?.();
		await settled();
		expect(client.flag('new-checkout', true)).toBe(false);
	});

	test('identify asks again, with the user', async () => {
		start();
		await client.ready(1000);
		client.identify('u_4932', { email: 'ana@example.com', company: 'Shop X' });
		await client.ready(1000);
		expect(flagAsks.at(-1)).toMatchObject({
			env: 'production',
			context: { id: 'u_4932', email: 'ana@example.com', company: 'Shop X' }
		});
	});
});

describe('errors and logs', () => {
	test("the site's unhandled error goes in the envelope, without stopping the normal behavior", async () => {
		start();
		window.dispatchEvent(
			new ErrorEvent('error', { error: new TypeError('broke'), message: 'broke' })
		);
		await client.flush(1000);
		const [req] = sent.filter((r) => r.url === `${HOST}/api/1/envelope/`);
		expect(req!.headers['x-sentry-auth']).toContain(`sentry_key=${PUB}`);
		const event = JSON.parse(req!.body.split('\n')[2]!);
		expect(event).toMatchObject({
			platform: 'javascript',
			request: { url: 'https://shop.example/cart' }
		});
		expect(event.exception.values.at(-1)).toMatchObject({
			type: 'TypeError',
			value: 'broke',
			mechanism: { handled: false }
		});
		// without a bundler, there is nothing to say about the map
		expect(event).not.toHaveProperty('debug_meta');
	});

	test('the error carries the debug id the bundler put in the file', async () => {
		const id = '41111111-1111-4111-8111-111111111111';
		const stack = (line: number) =>
			`Error: x\n    at charge (https://shop.example/assets/app.js:1:${line})`;
		vi.stubGlobal('_sentryDebugIds', { [stack(350)]: id });
		start();
		const error = new Error('did not charge');
		error.stack = stack(900);
		client.captureError(error);
		await client.flush(1000);
		const [req] = sent.filter((r) => r.url === `${HOST}/api/1/envelope/`);
		expect(JSON.parse(req!.body.split('\n')[2]!).debug_meta).toEqual({
			images: [{ type: 'sourcemap', code_file: 'https://shop.example/assets/app.js', debug_id: id }]
		});
	});

	test('half an emoji is sent as U+FFFD, in the log, the event, the error and the flags request', async () => {
		start();
		client.identify('u_1', { company: 'Shop \ud83d' });
		client.info('half \ud83d');
		client.track(`${'a'.repeat(199)}😀`);
		client.captureError(new Error('failed \ud83d'));
		await client.flush(1000);
		for (const r of sent) expect(r.body).not.toMatch(/\\ud[89a-f]/i);
		expect(bodies('/v1/logs')[0]!['message']).toBe('half \ufffd');
		expect(bodies('/v1/events').map((e) => e['name'])).toContain('a'.repeat(199));
		expect(flagAsks.at(-1)).toMatchObject({ context: { company: 'Shop \ufffd' } });
	});

	test('console.warn and console.error are sent; console.log is not, by default', async () => {
		const console = fakeConsole();
		start({}, console);
		console.log('console only');
		console.warn('careful');
		console.error('failed');
		await client.flush(1000);
		expect(bodies('/v1/logs').map((l) => [l['level'], l['message'], l['logger']])).toEqual([
			['warn', 'careful', 'console'],
			['error', 'failed', 'console']
		]);
	});

	test("a project that did not allow browser logs: stops sending, without flooding the site's console", async () => {
		answer = (req) =>
			req.url.endsWith('/v1/logs')
				? { ok: false, retry: false, status: 403, code: 'public_key' }
				: { ok: true };
		start();
		client.warn('one');
		await client.flush(1000);
		client.warn('two');
		await client.flush(500);
		expect(sent.filter((r) => r.url.endsWith('/v1/logs'))).toHaveLength(1);
		expect(warnings).toEqual([]);
	});

	test('the password and the CPF are not sent, not even if beforeSend tries to put them back', async () => {
		start({ beforeSend: (item) => ({ ...item, data: { ...item.data, token: 'abc' } }) });
		client.warn('signup 529.982.247-25', { password: 'must-not-leak' });
		await client.flush(1000);
		const [line] = bodies('/v1/logs');
		expect(line).toMatchObject({
			message: 'signup [redacted]',
			password: '[redacted]',
			token: '[redacted]'
		});
	});
});

describe('the traceparent', () => {
	test('the beginning of a URL does not go on into another host', async () => {
		start({ tracePropagationTargets: ['https://api.shop.example'] });
		await fetch('https://api.shop.example/orders');
		await fetch('https://api.shop.example.other.example/orders');
		expect(siteCalls.map((c) => c.traceparent !== null)).toEqual([true, false]);
	});

	test('goes to the site itself and to the configured targets, never to third parties nor to Fita', async () => {
		start({ tracePropagationTargets: ['https://api.shop.example/'] });
		await fetch('/v1/checkout');
		await fetch('https://api.shop.example/orders');
		await fetch('https://payments.third.example/charge');
		await fetch(`${HOST}/v1/logs`);
		const tp = Object.fromEntries(
			siteCalls.map((c) => [
				new URL(c.url, location.href).host + new URL(c.url, location.href).pathname,
				c.traceparent
			])
		);
		expect(tp['shop.example/v1/checkout']).toMatch(/^00-[0-9a-f]{32}-[0-9a-f]{16}-01$/);
		expect(tp['api.shop.example/orders']).toMatch(/^00-/);
		expect(tp['payments.third.example/charge']).toBeNull();
		expect(tp['in-br.fita.sh/v1/logs']).toBeNull();
	});
});

test('strange input and a beforeSend that throws do not take the site down', async () => {
	start({
		beforeSend: () => {
			throw new Error('bug in the site');
		}
	});
	expect(() => {
		client.info(undefined as unknown as string);
		client.captureError(null);
		client.track(42 as unknown as string);
		client.identify('');
		client.flag(undefined as unknown as string, true);
	}).not.toThrow();
	await client.flush(500);
});
