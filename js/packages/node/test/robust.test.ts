// What the app passes may throw when read (a getter, a `Proxy`, a `toString`), and may throw something that isn't
// even an error. None of it comes back to the app, and the data goes out without what can't be read.
import { afterEach, beforeEach, describe, expect, test, vi } from 'vitest';

import { createClient } from '../src/client.ts';
import { fitaBunyan } from '../src/bunyan.ts';
import { fitaErrorHandler } from '../src/express.ts';
import { fitaKoa } from '../src/koa.ts';
import type { Fita, Options } from '../src/types.ts';
import { fitaWinston } from '../src/winston.ts';
import { fakeIngest, type FakeIngest } from './server.ts';

let ingest: FakeIngest;
let client: Fita;
let warnings: string[];

const boom = (): never => {
	throw new Error('unreadable');
};
/** Throws something that doesn't even become text: the SDK's warning must not break on it either. */
const nasty = (): never => {
	throw Object.create(null);
};
const dead = (): object => {
	const { proxy, revoke } = Proxy.revocable({}, {});
	revoke();
	return proxy;
};
const withGetter = (name: string, get: () => never): Record<string, unknown> =>
	Object.defineProperty({ order: 7 }, name, { enumerable: true, get });

function start(o: Options = {}): void {
	const quiet = () => {};
	client = createClient({
		console: {
			debug: quiet,
			log: quiet,
			info: quiet,
			warn: (...args: unknown[]) => warnings.push(args.join(' ')),
			error: quiet
		} as unknown as Console
	});
	client.init({
		release: 'test',
		key: 'fita_br_sec_test1234567890',
		host: ingest.url,
		console: false,
		flushOnExit: false,
		captureUncaught: false,
		metrics: 'app',
		...o
	});
}

async function sent(path: string): Promise<Record<string, any>[]> {
	await client.flush(2000);
	return ingest.received
		.filter((r) => r.path === path)
		.flatMap((r) =>
			path === '/api/1/envelope/'
				? [JSON.parse(r.body.split('\n')[2]!) as Record<string, any>]
				: (JSON.parse(r.body) as Record<string, any>[])
		);
}

beforeEach(async () => {
	warnings = [];
	ingest = await fakeIngest();
	start();
});
afterEach(async () => {
	await client.close(500);
	await ingest.close();
});

describe('only the field that cannot be read is lost', () => {
	test.each([
		['an error', boom],
		['something that does not even become text', nasty]
	])('in the log, the event and the error, with a getter that throws %s', async (_name, get) => {
		const fields = withGetter('customer', get);
		client.info('charging', fields);
		client.track('purchased', fields);
		client.captureError(new Error('failed'), fields);
		const expected = { order: 7, customer: '[unreadable]' };
		expect(await sent('/v1/logs')).toEqual([
			expect.objectContaining({ message: 'charging', ...expected })
		]);
		expect(await sent('/v1/events')).toEqual([
			expect.objectContaining({ name: 'purchased', properties: expected })
		]);
		expect(await sent('/api/1/envelope/')).toEqual([expect.objectContaining({ extra: expected })]);
		expect(warnings).toEqual([]);
	});

	test('a label that cannot be read: the measurement counts, with the other labels', async () => {
		client.metric('orders', 1, withGetter('customer', boom), { type: 'counter' });
		await client.flush(2000);
		const [body] = (await ingest.waitFor('/v1/metrics')).map((r) => r.body);
		expect(body).toContain('{"key":"order","value":{"stringValue":"7"}}');
		expect(body).toContain('"asDouble":1');
	});

	test('in identify, a field that cannot be read does not become user data', async () => {
		client.identify('u1', { company: 'Shop X', ...{} });
		client.identify('u2', withGetter('email', boom));
		expect((await sent('/v1/events')).map((e) => e['traits'])).toEqual([{ company: 'Shop X' }, {}]);
	});

	test('a whole object that cannot be read: the log goes out without the fields', async () => {
		client.info('charging', dead() as Record<string, unknown>);
		client.info(dead() as unknown as string);
		expect((await sent('/v1/logs')).map((l) => l['message'])).toEqual([
			'charging',
			'<Revoked Proxy>'
		]);
	});
});

describe('an app error that cannot be read is still sent', () => {
	test.each([
		['the message', 'message', '[unreadable]'],
		['the stack', 'stack', 'gateway down'],
		['the cause', 'cause', 'gateway down']
	])('%s throws', async (_name, property, value) => {
		const error = Object.defineProperty(new Error('gateway down'), property, { get: nasty });
		expect(client.captureError(error)).toMatch(/^[0-9a-f]{32}$/);
		const [event] = await sent('/api/1/envelope/');
		expect(event!['exception'].values.at(-1)).toMatchObject({ value });
	});

	test('the password of an object thrown in place of the error does not go', async () => {
		client.captureError({ code: 7, password: 'must-not-leak' });
		const [event] = await sent('/api/1/envelope/');
		expect(event!['exception'].values[0].value).toBe('{"code":7,"password":"[redacted]"}');
	});

	test('through the console too, with a stack that cannot be read', async () => {
		const out: Console = { ...console, log() {}, warn() {}, error() {} };
		await client.close(100);
		client = createClient({ console: out });
		client.init({ key: 'fita_br_sec_test1234567890', host: ingest.url, flushOnExit: false });
		const error = Object.defineProperty(new Error('gateway down'), 'stack', { get: boom });
		out.error('failed', error, { password: 'must-not-leak' });
		const [line] = await sent('/v1/logs');
		expect(line).toMatchObject({
			level: 'error',
			error: { name: 'Error', message: 'gateway down', stack: '[unreadable]' }
		});
		// how Node writes an error like this changes with its version
		expect(line!['message']).toMatch(/^failed .*\{ password: '\[redacted\]' \}$/s);
	});
});

describe('no call throws in the app', () => {
	test('with an id, options and names that cannot be read', () => {
		const id = { toString: nasty } as unknown as string;
		expect(() => {
			client.identify(id);
			client.metric('queue', 1, {}, withGetter('type', nasty));
			client.track('x', dead() as Record<string, unknown>);
			client.identify('u', null as unknown as undefined);
		}).not.toThrow();
		expect(client.flag(id, true)).toBe(true);
		expect(client.variant(id, 'old')).toBe('old');
	});

	test("withUser always runs the app's code, and returns what it returned", () => {
		expect(client.withUser(Object.create(null) as string, () => 'ran')).toBe('ran');
		expect(client.withUser('', () => 'ran')).toBe('ran');
		const result = dead();
		expect(
			Object.is(
				client.withUser('u1', () => result),
				result
			)
		).toBe(true);
	});

	test('a beforeSend that throws something that does not even become text: the item goes without it, and redacted', async () => {
		await client.close(100);
		start({ beforeSend: nasty });
		client.info('charging', { password: 'x' });
		expect(await sent('/v1/logs')).toEqual([
			expect.objectContaining({ message: 'charging', password: '[redacted]' })
		]);
		expect(warnings.join()).toContain('beforeSend threw an error');
	});

	test('a beforeSend that returns null, or something that is not an item, sends nothing', async () => {
		await client.close(100);
		const answers = [null, undefined, { type: 'log', data: null }];
		start({ beforeSend: () => answers.shift() as never });
		for (let i = 0; i < 3; i++) client.info('charging');
		expect(await sent('/v1/logs')).toEqual([]);
	});

	test("not even with the app's console broken", () => {
		const broken = createClient({ console: { warn: boom } as unknown as Console });
		expect(() => broken.init({ key: 'wrong' })).not.toThrow();
	});

	test("the framework's error handler gets the app's error, and not another", async () => {
		const error = withGetter('status', boom);
		const next = vi.fn();
		fitaErrorHandler(client)(error, { method: 'GET', url: '/x' }, {}, next);
		expect(Object.is(next.mock.calls[0]![0], error)).toBe(true);
		const thrown = await fitaKoa(client)({}, () => Promise.reject(error as unknown as Error)).catch(
			(e: unknown) => e
		);
		expect(Object.is(thrown, error)).toBe(true);
	});

	test("a logger's record with a field that cannot be read still becomes a log", async () => {
		const record = (message: string) =>
			Object.defineProperty({ level: 'info', order: 7, msg: message, message }, 'customer', {
				enumerable: true,
				get: boom
			});
		fitaBunyan(client).write(record('from bunyan'));
		fitaWinston({}, client).write(record('from winston'));
		const lines = await sent('/v1/logs');
		expect(lines.map((line) => [line['message'], line['order'], line['customer']])).toEqual([
			['from bunyan', 7, '[unreadable]'],
			['from winston', 7, '[unreadable]']
		]);
	});
});
