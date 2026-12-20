// @vitest-environment happy-dom
// What init accepts and rejects, the recording seen from the client and the settings made in Fita.
import { afterEach, beforeEach, describe, expect, test, vi } from 'vitest';

import type { Fita, Options, ReplayIntegration } from '../src/types.ts';
import { FakeFita, HOST, openPage, settled } from './helpers.ts';

let fita: FakeFita;
let client: Fita | undefined;

beforeEach(() => {
	openPage();
	fita = new FakeFita();
	window.fetch = async () => new Response('ok');
});
afterEach(async () => {
	vi.useRealTimers();
	await client?.close(100);
	client = undefined;
});

describe('init', () => {
	test.each([
		['no key', { key: '' }, 'no key'],
		['with the API key', { key: 'fita_br_api_test1234567890' }, "the public API's key"],
		['with the host over HTTP', { host: 'http://collector.example' }, 'the host must be HTTPS']
	])('%s: does not start, warns and nothing is sent', async (_name, options, warning) => {
		client = fita.start(options);
		client.track('x');
		expect(client.captureError(new Error('x'))).toBeUndefined();
		expect(await client.ready(10)).toBe(false);
		expect(await client.flush(10)).toBe(true);
		expect(fita.warnings()).toEqual([expect.stringContaining(warning)]);
		expect([fita.sent, fita.asked]).toEqual([[], []]);
	});

	test('enabled: false and no options do not start it, without a warning; the second init does not count', async () => {
		client = fita.start({ enabled: false });
		client.init(undefined as never);
		client.track('x');
		await client.flush(10);
		expect(fita.sent).toEqual([]);
		expect(fita.warnings()).toEqual([]);
		await client.close(10);

		client = fita.start({ service: 'shop' });
		client.init({ key: 'fita_us_pub_test1234567890', service: 'other' });
		client.info('x');
		await client.flush(500);
		expect(fita.logs()[0]).toMatchObject({ service: 'shop' });
		expect(fita.warnings()).toEqual([expect.stringContaining('the first configuration applies')]);
	});

	test('an invalid value becomes the default, with a warning', async () => {
		client = fita.start({
			logLevel: 'everything' as never,
			sessionSampleRate: 'a lot' as never,
			beforeSend: 'x' as never,
			tracePropagationTargets: 'x' as never,
			release: '2.14.1',
			host: 'https://collector.example/fita/'
		});
		client.debug('no');
		client.info('yes');
		client.captureError(new Error('x'));
		await client.flush(500);
		expect(fita.warnings()).toEqual([
			'the logLevel "everything" does not exist (debug, info, warn, error): using info.',
			'sessionSampleRate must be a number from 0 to 1: using 1.'
		]);
		const urls = fita.sent.map((r) => r.url);
		expect(urls).toContain('https://collector.example/fita/v1/logs');
		expect(urls.some((url) => url.startsWith(HOST))).toBe(false);
		expect(fita.sent.find((r) => r.url.endsWith('/v1/logs'))!.body).toContain('2.14.1');
	});
});

type Start = Parameters<ReplayIntegration['start']>[0];

describe('session replay', () => {
	let calls: string[];
	let context: Start | undefined;
	const replay = (over: object = {}): ReplayIntegration => ({
		name: 'replay',
		start(given) {
			context = given;
			calls.push('start');
			return {
				identify: (id) => void calls.push(`identify ${id}`),
				navigate: () => void calls.push('navigate'),
				error: (message) => void calls.push(`error ${message}`),
				stop: (discard) => void calls.push(`stop ${discard}`),
				flush: () => {},
				...over
			};
		}
	});
	const start = (o: Partial<Options>) => (client = fita.start(o));
	const replayId = (i: number) => fita.errors()[i]!['contexts']?.replay.replay_id as unknown;
	beforeEach(() => {
		calls = [];
		context = undefined;
	});

	test('an error from before it starts gets it recording, and a later one leads to the video', async () => {
		const c = start({ replay: replay() });
		c.captureError(new Error('early'));
		await settled();
		c.captureError(new Error('late'));
		// an unhandled error, the recording hears by itself
		window.dispatchEvent(new ErrorEvent('error', { error: new Error('loose') }));
		await c.flush(500);
		expect(calls).toEqual(['start', 'error early', 'error late']);
		expect([0, 1, 2].map(replayId)).toEqual(Array(3).fill(context!.visit.sessionId));
	});

	test('gets the choice made in Fita and the user, and its warning goes to the console once', async () => {
		fita.settings = { replay: { enabled: false, sample_rate: 0.5, on_error: 7 } };
		const c = start({ replay: replay() });
		c.identify('u_1');
		await settled();
		expect(context).toMatchObject({
			host: HOST,
			env: 'production',
			personId: 'u_1',
			settings: { enabled: false, sampleRate: 0.5, onError: undefined }
		});
		context!.warn('large page');
		context!.warn('large page');
		expect(fita.warnings()).toEqual(['large page']);
	});

	test('without page views in Analytics, it still knows about the page change', async () => {
		start({ replay: replay(), pageviews: false, breadcrumbs: false, traces: false });
		await settled();
		history.pushState({}, '', '/payment');
		history.replaceState({}, '', '/payment?x=1');
		await settled();
		history.pushState({}, '', '/cart');
		window.dispatchEvent(new Event('popstate'));
		await settled();
		expect(calls).toEqual(['start', 'navigate', 'navigate']);
		await client!.flush(500);
		expect(fita.events()).toEqual([]);
	});

	test('without an answer from Fita, it starts in 3 s, with the code only; a late answer does not count', async () => {
		vi.useFakeTimers();
		let late!: (r: Response) => void;
		fita.reply = (url) =>
			url.includes('/v1/browser')
				? new Promise((resolve) => (late = resolve))
				: Promise.resolve(new Response('{}'));
		start({ replay: replay() });
		await vi.advanceTimersByTimeAsync(2900);
		expect(calls).toEqual([]);
		await vi.advanceTimersByTimeAsync(200);
		expect(calls).toEqual(['start']);
		expect(context!.settings).toBeUndefined();
		late(new Response('{"replay":{"enabled":false}}'));
		await vi.advanceTimersByTimeAsync(10);
		expect(calls).toEqual(['start']);
	});

	test('with the settings rejected, the code applies; after close, it does not start', async () => {
		fita.reply = async () => new Response('{}', { status: 404 });
		start({ replay: replay() });
		await settled();
		expect(calls).toEqual(['start']);
		await client!.close(100);

		calls = [];
		start({ replay: replay() });
		await client!.close(0);
		await settled();
		expect(calls).toEqual([]);
	});

	test('one that breaks halfway becomes a single warning, and the site and the rest of the SDK carry on', async () => {
		const boom = () => {
			throw new Error('rrweb broke');
		};
		const c = start({
			replay: replay({ identify: boom, navigate: boom, error: boom, stop: boom })
		});
		await settled();
		c.identify('u_1');
		c.captureError(new Error('x'));
		history.pushState({}, '', '/other');
		await settled();
		c.consent(false);
		expect(fita.warnings()).toEqual([
			'internal error in session replay, the site carries on: rrweb broke'
		]);
		await c.flush(500);
		expect(fita.errors()).toHaveLength(1);
		expect(fita.events('identify')).toHaveLength(1);
	});
});
