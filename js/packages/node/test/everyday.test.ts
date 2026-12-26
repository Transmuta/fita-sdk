// What an app does every day without thinking of the SDK: nobody signed in, a query that only runs when awaited, an
// error passed as the fields, a database that is down, and a call before `init`.
import { afterEach, beforeEach, describe, expect, test } from 'vitest';

import { createClient } from '../src/client.ts';
import type { Fita, Options } from '../src/types.ts';
import { fakeIngest, type FakeIngest } from './server.ts';

let ingest: FakeIngest;
let client: Fita;
let warnings: string[];

const create = () =>
	createClient({
		console: {
			debug() {},
			log() {},
			info() {},
			error() {},
			warn: (...args: unknown[]) => warnings.push(args.map(String).join(' '))
		} as unknown as Console
	});
const init = (o: Options = {}) =>
	client.init({
		key: 'fita_br_sec_test1234567890',
		host: ingest.url,
		release: 'test',
		console: false,
		flushOnExit: false,
		captureUncaught: false,
		metrics: 'off',
		...o
	});
async function sent(path: string): Promise<Record<string, unknown>[]> {
	await client.flush(2000);
	const bodies = ingest.received.filter((r) => r.path === path).map((r) => r.body);
	return path === '/api/1/envelope/'
		? bodies.map((b) => JSON.parse(b.split('\n')[2]!) as Record<string, unknown>)
		: bodies.flatMap((b) => JSON.parse(b) as Record<string, unknown>[]);
}

beforeEach(async () => {
	warnings = [];
	ingest = await fakeIngest();
	client = create();
});
afterEach(async () => {
	await client.close(500);
	await ingest.close();
});

describe('nobody signed in', () => {
	test.each([[undefined], [null], [NaN], ['undefined']])(
		'withUser(%s) runs the function with no user',
		async (id) => {
			init();
			const ran = client.withUser(id as never, () => {
				client.info('visit');
				client.track('saw');
				client.captureError(new Error('x'));
				return 'ran';
			});
			expect(ran).toBe('ran');
			expect((await sent('/v1/logs'))[0]).not.toHaveProperty('user_id');
			const [event] = await sent('/v1/events');
			expect(event).toMatchObject({ visitor_id: 'server' });
			expect(event).not.toHaveProperty('person_id');
			expect((await sent('/api/1/envelope/'))[0]).not.toHaveProperty('user');
		}
	);

	test('identify without an id sends nothing, and warns', async () => {
		init();
		client.identify(undefined as never, { email: 'ana@example.com' });
		expect(await sent('/v1/events')).toEqual([]);
		expect(warnings.join()).toContain("identify needs the user's id");
	});
});

describe('a job that is a query, which only runs when awaited', () => {
	const query = (run: () => Promise<unknown>) =>
		({
			then: (ok?: (v: unknown) => unknown, ko?: (e: unknown) => unknown) => run().then(ok, ko)
		}) as PromiseLike<unknown>;

	test('the heartbeat waits for it, and says it failed', async () => {
		init();
		const failed = client.withHeartbeat('cleanup', () =>
			query(async () => {
				await new Promise((resolve) => setTimeout(resolve, 30));
				throw new Error('no table');
			})
		);
		await expect(failed).rejects.toThrow('no table');
		const [checkIn] = await sent('/api/1/envelope/');
		expect(checkIn).toMatchObject({ monitor_slug: 'cleanup', status: 'error' });
		expect(checkIn!['duration']).toBeGreaterThanOrEqual(0.025);
	});

	test('it runs once, and its result comes back', async () => {
		init();
		let runs = 0;
		const rows = await client.withHeartbeat('cleanup', () => query(() => Promise.resolve(++runs)));
		expect([rows, runs]).toEqual([1, 1]);
		expect((await sent('/api/1/envelope/'))[0]).toMatchObject({ status: 'ok' });
	});
});

describe('errors', () => {
	test('one passed as the fields of a log is not lost', async () => {
		init();
		const cause = Object.assign(new Error('refused'), { code: 'ECONNREFUSED' });
		client.error('payment failed', new Error('gateway timeout', { cause }));
		expect((await sent('/v1/logs'))[0]).toMatchObject({
			message: 'payment failed',
			error: {
				name: 'Error',
				message: 'gateway timeout',
				stack: expect.stringContaining('everyday.test.ts') as unknown,
				cause: { message: 'refused', code: 'ECONNREFUSED' }
			}
		});
	});

	test("the driver's code and constraint are fields of the error; the app's own fields win", async () => {
		init();
		const error = Object.assign(new Error('duplicate key'), {
			code: '23505',
			constraint: 'users_email_key',
			detail: 'Key (email)=(ana@example.com) already exists.'
		});
		client.captureError(error, { order: 7, 'error.code': 'mine' });
		const [event] = await sent('/api/1/envelope/');
		expect(event!['extra']).toEqual({
			order: 7,
			'error.code': 'mine',
			'error.constraint': 'users_email_key'
		});
	});

	test('captureError with nothing says so', async () => {
		init();
		client.captureError(undefined);
		expect((await sent('/api/1/envelope/'))[0]).toMatchObject({
			exception: {
				values: [{ type: 'Error', value: 'No error was given (undefined)', mechanism: {} }]
			}
		});
	});
});

describe('before init', () => {
	test.each<[string, (c: Fita) => unknown]>([
		['fita.info', (c) => c.info('x')],
		['fita.captureError', (c) => c.captureError(new Error('x'))],
		['fita.track', (c) => c.track('x')],
		['fita.identify', (c) => c.identify('u1')],
		['fita.metric', (c) => c.metric('x', 1)],
		['fita.flag', (c) => c.flag('x', false)],
		['fita.variant', (c) => c.variant('x', 'a')],
		['fita.heartbeat', (c) => c.heartbeat('x')],
		['fita.withHeartbeat', (c) => c.withHeartbeat('x', () => 1)]
	])('%s warns, once, that what it gave is lost', (name, call) => {
		call(client);
		call(client);
		client.info('another');
		expect(warnings).toHaveLength(1);
		expect(warnings[0]).toContain(`${name} was used before fita.init`);
	});

	test('an app that turned the SDK off hears nothing', () => {
		init({ enabled: false });
		client.info('x');
		client.flag('x', false);
		expect(warnings).toEqual([]);
	});
});

test('each wrong option has its own warning', () => {
	init({ batch: { intervalMs: 1, maxItems: 1e9 } });
	expect(warnings.filter((w) => w.includes('batch.'))).toHaveLength(2);
});
