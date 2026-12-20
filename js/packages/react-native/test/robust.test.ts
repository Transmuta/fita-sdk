// What protects the app: an object of its own that cannot be read, a full disk, a native module that fails, Fita down,
// an absurd timeout and someone else's error handler. None of this can throw in the app or silence the SDK.
import { afterEach, beforeEach, describe, expect, test, vi } from 'vitest';

import type { Fita, NavigationRef } from '../src/types.ts';
import { boom, broken, Phone, PUB, settled } from './helpers.ts';

let phone: Phone;
let client: Fita | undefined;

beforeEach(() => {
	phone = new Phone();
});
afterEach(async () => {
	vi.useRealTimers();
	await client?.close(10);
	client = undefined;
});

describe('an object from the app that throws when read', () => {
	test('only the field that cannot be read disappears, and the rest of the log, the error and the event is sent', async () => {
		client = phone.start();
		client.info('charging', broken('customer', { order: 7 }));
		client.captureError(new Error('gateway down'), broken('customer', { order: 7 }));
		client.track('purchased', broken('customer', { order: 7 }));
		client.identify('u_1', broken('email', { company: 'Shop X' }));
		await client.flush(500);
		const expected = { order: 7, customer: '[unreadable]' };
		expect(phone.logs()[0]).toMatchObject({ message: 'charging', ...expected });
		expect(phone.errors()[0]!['extra']).toEqual(expected);
		expect(phone.events('event').at(-1)!['properties']).toEqual(expected);
		expect(phone.events('identify')[0]!['traits']).toEqual({ company: 'Shop X' });
		expect(phone.warnings).toEqual([]);
	});

	test('no call throws in the app', async () => {
		client = phone.start({
			beforeSend: () => {
				throw Object.create(null);
			}
		});
		const c = client;
		const evil = { toString: boom, toJSON: boom };
		for (const call of [
			() => c.warn(evil as never),
			() => c.captureError(evil),
			() => c.captureError(Object.assign(new Error(), { message: evil })),
			() => c.identify(evil as never),
			() => c.track(evil as never),
			() => c.screen(evil as never),
			() => phone.console.error(evil),
			() => phone.unhandled!(1, { ...evil })
		])
			expect(call).not.toThrow();
		expect(c.flag(evil as never, true)).toBe(true);
		await c.flush(500);
		expect(phone.logs().map((l) => l['message'])).toEqual(['[unreadable]', '[unreadable]']);
		expect(phone.errors()).toHaveLength(3);
	});
});

describe('a password in an object that becomes text', () => {
	test('is not sent through the message, the console, the error or the rejected promise', async () => {
		client = phone.start({ redact: ['insurance'] });
		const account = {
			order: 7,
			account: { password: 'must-not-leak', insurance: 'must-not-leak' }
		};
		client.info(account as never);
		phone.console.error('signing in', account);
		client.captureError(account);
		client.captureError(new Error('login', { cause: account }));
		phone.unhandled!(1, [account]);
		await client.flush(500);
		const clean = '{"order":7,"account":{"password":"[redacted]","insurance":"[redacted]"}}';
		expect(phone.logs().map((l) => l['message'])).toEqual([clean, `signing in ${clean}`]);
		expect(phone.errors().map((e) => e['exception'].values[0].value as string)).toEqual([
			clean,
			clean,
			`[${clean}]`
		]);
		expect(phone.everything()).not.toContain('must-not-leak');
	});
});

test('an error in place of the message is sent with its message', async () => {
	client = phone.start();
	client.error(new TypeError('broke') as never);
	client.info({ error: 7 } as never);
	await client.flush(500);
	expect(phone.logs().map((l) => l['message'])).toEqual(['TypeError: broke', '{"error":7}']);
});

test('the password of an object the app already turned into text is not sent through any entry point', async () => {
	client = phone.start({ redact: ['insurance'] });
	const json = JSON.stringify({ password: 'must-not-leak', insurance: 'must-not-leak' });
	client.info(`login ${json}`, { body: json });
	phone.console.error('signing in', json);
	client.captureError(new Error(json, { cause: json }), { body: json });
	client.track(json, { body: json });
	client.screen(json);
	await client.flush(500);
	const clean = '{"password":"[redacted]","insurance":"[redacted]"}';
	expect(phone.logs().map((l) => l['message'])).toEqual([`login ${clean}`, `signing in ${clean}`]);
	expect(phone.errors()).toHaveLength(1);
	expect(phone.events('pageview').at(-1)!['path']).toBe(`/${clean}`);
	expect(phone.everything()).not.toContain('must-not-leak');
});

test('the same error captured twice is sent once, with the same id', async () => {
	client = phone.start();
	const error = new Error('gateway down');
	const id = client.captureError(error);
	expect(client.captureError(error)).toBe(id);
	phone.unhandled!(1, error);
	expect(client.captureError('went down')).not.toBe(client.captureError('went down'));
	await client.flush(500);
	expect(phone.errors()).toHaveLength(3);
	expect(phone.errors()[0]!['event_id']).toBe(id);
});

test("a log with 250 fields is sent with the message, the level, the time and the screen, and 200 of the app's fields", async () => {
	client = phone.start();
	client.screen('Home');
	client.info('full', Object.fromEntries(Array.from({ length: 250 }, (_, i) => [`c${i}`, i])));
	await client.flush(500);
	const [line] = phone.logs();
	expect(line).toMatchObject({ message: 'full', level: 'info', screen: '/Home' });
	expect(line!['dt']).toEqual(expect.any(String));
	expect(Object.keys(line!).filter((name) => /^c\d+$/.test(name))).toHaveLength(200);
});

describe('the native module', () => {
	// the native side only sends to the address `startNative` gave
	test('with nativeCrashes: false, the SDK keeps sending, and native crashes stay off', async () => {
		client = phone.start({ nativeCrashes: false });
		client.info('goes out');
		expect(await client.flush(500)).toBe(true);
		expect(phone.logs()).toHaveLength(1);
		expect(await client.ready(500)).toBe(true);
		expect(phone.told[0]).toEqual(['startNative', expect.objectContaining({ key: '' })]);
	});

	test('when on, native crashes get the key', () => {
		client = phone.start();
		expect(phone.told[0]).toEqual(['startNative', expect.objectContaining({ key: PUB })]);
	});

	test('in development, the module does not start and Fita is not asked', async () => {
		client = phone.start({ env: 'development' });
		client.identify('u_1');
		client.track('x');
		expect(await client.ready(20)).toBe(false);
		expect(await client.flush(50)).toBe(true);
		expect(phone.sent).toEqual([]);
		expect(phone.told.map(([name]) => name)).not.toContain('startNative');
		expect([...phone.disk.keys()]).not.toContain('queue-events');
	});

	test('one that breaks in everything but the random bytes and sending: the SDK carries on, and warns once', async () => {
		const { random, send } = phone.native;
		const native = { random, send, read: boom, write: boom, remove: boom, info: boom };
		client = phone.start(
			{},
			{
				...native,
				startNative: phone.native.startNative,
				identify: boom,
				setContext: boom,
				close: boom
			}
		);
		client.identify('u_1');
		client.screen('home');
		client.info('goes out');
		expect(await client.flush(500)).toBe(true);
		expect(phone.logs()[0]).toMatchObject({ user_id: 'u_1', service: 'react-native' });
		client.consent(false);
		expect(await client.close(10)).toBe(true);
		expect(phone.warnings).toEqual([expect.stringContaining('the native module failed')]);
	});

	test('without random numbers, the SDK does not start, and the app does not notice', async () => {
		client = phone.start({}, { ...phone.native, random: () => '' });
		expect(() => {
			client!.info('x');
			client!.captureError(new Error('x'));
		}).not.toThrow();
		expect(client.flag('new-checkout', true)).toBe(true);
		expect(phone.warnings).toEqual([expect.stringContaining('no random bytes')]);
	});

	test('a device that does not describe itself uses the default names, and garbage on disk does not count', async () => {
		phone.info = undefined;
		for (const name of ['visitor', 'session', 'flags', 'queue-logs'])
			phone.disk.set(name, '{"garbage');
		client = phone.start();
		client.info('x');
		await client.flush(500);
		expect(phone.logs()).toEqual([expect.objectContaining({ service: 'react-native' })]);
		expect(phone.logs()[0]).not.toHaveProperty('release');
	});
});

describe('a full disk', () => {
	test('a queue that did not fit is stored once it fits again, without needing a new item', async () => {
		phone.answer = () => ({ status: 0 });
		let full = true;
		client = phone.start(
			// without consent, coming back from the background sends no event
			{ consent: 'pending' },
			{
				...phone.native,
				write: (name, text) => (full ? false : phone.native.write(name, text))
			}
		);
		client.info('stored');
		phone.goes('background');
		expect(phone.disk.has('queue-logs')).toBe(false);
		full = false;
		phone.goes('active');
		phone.goes('background');
		expect(phone.disk.get('queue-logs')).toContain('stored');
	});
});

describe('the queue', () => {
	test('is written to the device by itself, 1 s later, and leaves it when it is sent', async () => {
		vi.useFakeTimers();
		phone.answer = () => ({ status: 503 });
		client = phone.start();
		client.info('waiting');
		expect(phone.disk.has('queue-logs')).toBe(false);
		await vi.advanceTimersByTimeAsync(1100);
		expect(phone.disk.get('queue-logs')).toContain('waiting');
		phone.answer = () => ({ status: 202 });
		await vi.advanceTimersByTimeAsync(5000);
		expect(phone.disk.has('queue-logs')).toBe(false);
	});

	test('offline for a long time, drops the lowest level, and warns', async () => {
		phone.answer = () => ({ status: 0 });
		client = phone.start({ console: false });
		client.error('the one that matters');
		for (let i = 0; i < 120; i++) client.info('x'.repeat(30_000));
		expect(phone.warnings).toEqual([expect.stringMatching(/the logs queue is full.*\d+ items/)]);
		phone.goes('background');
		expect(phone.disk.get('queue-logs')).toContain('the one that matters');
	});

	test.each([
		[401, 'the key was rejected'],
		[403, 'rejected (no_plan): the plan does not include the product'],
		[302, 'a redirect (302)'],
		[413, 'rejected (413 no_plan)']
	])(
		'a %i rejection is warned about, and what was rejected does not come back',
		async (status, warning) => {
			phone.answer = ({ path }) =>
				path === '/v1/logs' ? { status, body: '{"error":{"code":"no_plan"}}' } : { status: 202 };
			client = phone.start();
			client.info('x');
			expect(await client.flush(500)).toBe(true);
			expect(phone.logs()).toHaveLength(1);
			expect(phone.warnings).toEqual([expect.stringContaining(warning)]);
		}
	);

	test('a native side that rejects the request counts as offline', async () => {
		client = phone.start({}, { ...phone.native, send: () => Promise.reject(new Error('x')) });
		client.info('x');
		expect(await client.flush(50)).toBe(false);
	});
});

describe('flags', () => {
	test('offline, the fetch is retried, more and more slowly; another user fetches right away', async () => {
		vi.useFakeTimers();
		phone.answer = ({ path }) => ({ status: path === '/v1/flags' ? 0 : 202 });
		client = phone.start();
		await vi.advanceTimersByTimeAsync(10);
		expect(phone.asks()).toHaveLength(1);
		await vi.advanceTimersByTimeAsync(3100);
		expect(phone.asks()).toHaveLength(3);
		await vi.advanceTimersByTimeAsync(3000);
		expect(phone.asks()).toHaveLength(3);
		phone.answer = () => ({ status: 202 });
		client.identify('u_1');
		await vi.advanceTimersByTimeAsync(10);
		expect(phone.sent.filter((r) => r.path === '/v1/flags').at(-1)!.body).toContain('u_1');
		expect(client.flag('new-checkout', false)).toBe(true);
	});

	test.each([
		[403, 'the flags were rejected (403)'],
		[301, 'a redirect (301)'],
		[404, undefined]
	])(
		'a %i rejection is not repeated, and the flag stays on the fallback',
		async (status, warning) => {
			vi.useFakeTimers();
			phone.answer = ({ path }) => ({ status: path === '/v1/flags' ? status : 202 });
			client = phone.start();
			await vi.advanceTimersByTimeAsync(120_000);
			expect(phone.sent.filter((r) => r.path === '/v1/flags')).toHaveLength(1);
			expect(client.variant('new-checkout', 'default')).toBe('default');
			expect(phone.warnings).toEqual(warning ? [expect.stringContaining(warning)] : []);
		}
	);

	test("a user that changes in the meantime: the previous user's answer does not count", async () => {
		const held: ((r: { status: number }) => void)[] = [];
		phone.answer = ({ path }) =>
			path === '/v1/flags' ? new Promise((resolve) => held.push(resolve)) : { status: 202 };
		client = phone.start();
		client.identify('u_1');
		held[0]!({ status: 202 });
		await settled();
		expect(client.flag('new-checkout', false)).toBe(false);
		expect(held).toHaveLength(2);
		held[1]!({ status: 202 });
		expect(await client.ready(500)).toBe(true);
		expect(client.flag('new-checkout', false)).toBe(true);
	});

	test('the stored ones apply right away on the next launch, for up to 24 h', async () => {
		client = phone.start();
		await client.ready(500);
		await client.close(100);
		phone.answer = () => ({ status: 0 });
		client = phone.start();
		expect(client.flag('new-checkout', false)).toBe(true);
		await client.close(10);
		const saved = JSON.parse(phone.disk.get('flags')!) as { at: number };
		for (const at of [saved.at - 25 * 3600_000, saved.at + 3600_000]) {
			phone.disk.set('flags', JSON.stringify({ ...saved, at }));
			client = phone.start();
			expect(client.flag('new-checkout', false)).toBe(false);
			await client.close(10);
		}
	});

	test('after close, they answer with what they already know, without telling the native side; constructor is not a flag', async () => {
		client = phone.start();
		await client.ready(500);
		expect(client.variant('constructor', 'default')).toBe('default');
		await client.close(500);
		const told = phone.told.length;
		expect(client.flag('new-checkout', false)).toBe(true);
		expect(phone.told).toHaveLength(told);
		expect(await client.ready(10)).toBe(true);
		expect(await client.flush(10)).toBe(false);
		expect(await client.close()).toBe(true);
	});

	test('an endless timeout waits, instead of ending right away', async () => {
		let free!: () => void;
		const held = new Promise<void>((resolve) => (free = resolve));
		phone.answer = async () => (await held, { status: 202 });
		client = phone.start();
		client.info('x');
		const answers: string[] = [];
		void client.ready(Infinity).then((v) => answers.push(`ready ${v}`));
		void client.flush(1e12).then((v) => answers.push(`flush ${v}`));
		await settled(40);
		expect(answers).toEqual([]);
		free();
		await settled(20);
		expect(answers.sort()).toEqual(['flush true', 'ready true']);
	});
});

describe('unhandled errors', () => {
	test('a previous handler that brings the app down by throwing still brings it down', async () => {
		const loose: unknown[] = [];
		const onLoose = (reason: unknown) => loose.push(reason);
		process.on('unhandledRejection', onLoose);
		const previous = vi.fn((error: unknown) => {
			throw error;
		});
		phone.handler = previous;
		client = phone.start();
		vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
		const error = new Error('broke');
		phone.handler(error, true);
		// the error comes out of a timer, loose, as it would without the SDK
		await expect(vi.advanceTimersByTimeAsync(3000)).rejects.toBe(error);
		vi.useRealTimers();
		await settled();
		process.off('unhandledRejection', onLoose);
		expect(previous).toHaveBeenCalledTimes(1);
		expect(loose).toEqual([]);
	});

	test('a second error, with the app already going down, goes straight through; with a silent Fita, the app goes down in 2.5 s', async () => {
		const previous = vi.fn();
		phone.handler = previous;
		phone.answer = () => new Promise(() => {});
		client = phone.start();
		vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
		phone.handler(new Error('first'), true);
		expect(previous).not.toHaveBeenCalled();
		phone.handler(new Error('second'), true);
		expect(previous).toHaveBeenCalledTimes(1);
		await vi.advanceTimersByTimeAsync(2600);
		expect(previous).toHaveBeenCalledTimes(2);
	});

	test('after close, the handler is the previous one again, unless another came in on top', async () => {
		const previous = vi.fn();
		phone.handler = previous;
		client = phone.start();
		await client.close(10);
		expect(phone.handler).toBe(previous);
		client = phone.start();
		const other = vi.fn();
		phone.handler = other;
		await client.close(10);
		expect(phone.handler).toBe(other);
	});

	test('in development, a rejected promise still shows in the console, without becoming a log', async () => {
		phone.globals['__DEV__'] = true;
		client = phone.start();
		phone.unhandled!(7, new Error('network down'));
		phone.unhandled!(8, { code: 1 });
		await client.flush(500);
		expect(phone.warnings[0]).toMatch(
			/Possible unhandled promise rejection \(id: 7\):\nnetwork down/
		);
		expect(phone.warnings[1]).toContain('{"code":1}');
		expect(phone.logs()).toEqual([]);
		expect(phone.errors()).toHaveLength(2);
	});

	test('with captureUncaught: false, or without ErrorUtils and Hermes, nothing is replaced', () => {
		client = phone.start({ captureUncaught: false });
		expect([phone.handler, phone.unhandled]).toEqual([undefined, undefined]);
		phone.globals = {};
		expect(() => phone.start()).not.toThrow();
	});
});

describe('navigation', () => {
	const container = (o: object) => o as NavigationRef;

	test('the ref directly, the screen ready later, the same screen once, and nothing after close', async () => {
		vi.useFakeTimers();
		let name: string | undefined;
		let ready = false;
		let listener = () => {};
		const removed = vi.fn();
		client = phone.start({
			navigation: container({
				isReady: () => ready,
				getCurrentRoute: () => (name ? { name } : undefined),
				addListener: (_type: string, cb: () => void) => ((listener = cb), removed)
			})
		});
		await vi.advanceTimersByTimeAsync(500);
		ready = true;
		name = 'home';
		await vi.advanceTimersByTimeAsync(200);
		listener();
		name = 'checkout';
		listener();
		await client.flush(500);
		expect(phone.events('pageview').map((e) => e['path'])).toEqual(['/home', '/checkout']);
		await client.close(100);
		expect(removed).toHaveBeenCalledTimes(1);
		name = 'after';
		expect(listener).not.toThrow();
	});

	test('one that never mounts stops being looked for after 60 s, and one that breaks does not reach the app', async () => {
		vi.useFakeTimers();
		const isReady = vi.fn(() => false);
		client = phone.start({
			navigation: container({ current: { isReady, getCurrentRoute: boom } })
		});
		await vi.advanceTimersByTimeAsync(70_000);
		expect(isReady).toHaveBeenCalledTimes(600);
		await client.close(10);
		client = phone.start({ navigation: container({ current: { getCurrentRoute: boom } }) });
		await vi.advanceTimersByTimeAsync(300);
		expect(phone.warnings).toEqual([expect.stringContaining('internal error in navigation')]);
		await client.close(10);
		client = phone.start({ navigation: container({ current: null }) });
		await vi.advanceTimersByTimeAsync(300);
	});
});

describe("the app's lifecycle", () => {
	test('after half an hour in the background it is another visit, which counts the screen again', async () => {
		vi.useFakeTimers({ toFake: ['Date'] });
		client = phone.start();
		client.screen('home');
		phone.goes('inactive');
		phone.goes('background');
		vi.setSystemTime(Date.now() + 10 * 60_000);
		phone.goes('active');
		phone.goes('background');
		vi.setSystemTime(Date.now() + 31 * 60_000);
		phone.goes('active');
		await client.flush(500);
		const sessions = phone.events().map((e) => [e['name'] ?? e['path'], e['session_id']] as const);
		expect(sessions.map(([what]) => what)).toEqual([
			'app.open',
			'/home',
			'app.open',
			'app.open',
			'/home'
		]);
		const ids = sessions.map(([, id]) => id as string);
		expect(new Set(ids.slice(0, 3)).size).toBe(1);
		expect(new Set(ids.slice(3)).size).toBe(1);
		expect(ids[3]).not.toBe(ids[0]);
	});

	test('the visit continues on the next launch, for up to half an hour', async () => {
		vi.useFakeTimers({ toFake: ['Date'] });
		const session = async () => {
			phone.sent = [];
			client = phone.start();
			client.track('x');
			await client.close(500);
			return phone.events('event').at(-1)!['session_id'] as string;
		};
		const first = await session();
		vi.setSystemTime(Date.now() + 29 * 60_000);
		expect(await session()).toBe(first);
		vi.setSystemTime(Date.now() + 31 * 60_000);
		expect(await session()).not.toBe(first);
	});

	test('the startup time is only sent when the process has just been born', async () => {
		phone.info = { processStart: Date.now() - 10 * 60_000, firstStart: true };
		client = phone.start();
		await settled();
		await client.flush(500);
		expect(phone.events('event')[0]!['properties']).toEqual({ cold: true });
	});
});

describe('init', () => {
	test('an invalid option becomes the default, with a warning, and the second init does not count', async () => {
		client = phone.start({
			logLevel: 'everything' as never,
			redact: { allow: ['password'] },
			region: 'us',
			batch: { maxItems: 9999 },
			beforeSend: 'x' as never,
			tracePropagationTargets: 'x' as never,
			service: 'shop',
			release: '9.9'
		});
		client.init({ key: PUB });
		client.debug('not sent');
		client.info('sent', { password: 'x' });
		await client.flush(500);
		expect(phone.logs()).toEqual([
			expect.objectContaining({ password: '[redacted]', service: 'shop', release: '9.9' })
		]);
		expect(phone.warnings.map((w) => /region|logLevel|allow|maxItems|first/.exec(w)?.[0])).toEqual([
			'region',
			'logLevel',
			'allow',
			'maxItems',
			'first'
		]);
	});

	test('enabled: false does not start it; close on one that did not start answers true', async () => {
		client = phone.start({ enabled: false });
		client.info('x');
		expect(await client.flush(10)).toBe(false);
		expect(await client.close()).toBe(true);
		expect([phone.sent, phone.warnings]).toEqual([[], []]);
	});

	test('a console the app wants whole is sent whole, and one it does not want is not sent', async () => {
		client = phone.start({ console: 'all', logLevel: 'debug' });
		phone.console.debug('a', 1);
		phone.console.log('b', { c: [1] });
		phone.console.warn(new TypeError('d'));
		await client.close(500);
		expect(phone.logs().map((l) => [l['level'], l['message']])).toEqual([
			['debug', 'a 1'],
			['info', 'b {"c":[1]}'],
			['warn', 'TypeError: d']
		]);
		phone.sent = [];
		client = phone.start({ console: false });
		phone.console.error('e');
		await client.flush(500);
		expect(phone.logs()).toEqual([]);
	});

	test('identify without an id, or with an invalid one, changes nothing', async () => {
		client = phone.start();
		for (const id of ['', null, undefined, {}]) client.identify(id as never);
		client.captureError(null);
		client.captureError(undefined);
		client.identify(7, { email: 8 as never });
		await client.flush(500);
		expect(phone.events('identify')).toEqual([
			expect.objectContaining({ person_id: '7', traits: {} })
		]);
		expect(phone.errors()).toEqual([]);
	});
});
