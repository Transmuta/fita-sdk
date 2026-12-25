// `@fita-sh/node/sveltekit`: the `handle` and `handleError` hooks, with the shapes SvelteKit 2 and 3 hand them, on a
// real Node server as adapter-node runs it (the Node request in `event.platform.req`). The whole app, built and
// served, is in e2e/sveltekit.
import { createServer, type IncomingMessage, type Server } from 'node:http';
import { afterEach, beforeEach, describe, expect, test, vi } from 'vitest';

import { createClient } from '../src/client.ts';
import { fitaHandle, fitaHandleError } from '../src/sveltekit.ts';
import type { Fita } from '../src/types.ts';
import { fakeIngest, type FakeIngest } from './server.ts';

const KEY = 'fita_br_sec_test1234567890';
const quiet = { debug() {}, log() {}, info() {}, warn() {}, error() {} } as unknown as Console;

let ingest: FakeIngest;
let client: Fita;
let servers: Server[];

beforeEach(async () => {
	for (const name of Object.keys(process.env))
		if (name.startsWith('FITA_')) delete process.env[name];
	ingest = await fakeIngest();
	servers = [];
	client = createClient({ console: quiet });
	client.init({
		key: KEY,
		host: ingest.url,
		release: 'test',
		console: false,
		flushOnExit: false,
		captureUncaught: false,
		service: 'web'
	});
});
afterEach(async () => {
	await client.close(500);
	for (const s of servers) s.close();
	await ingest.close();
});

type Event = {
	route: { id: string | null };
	url: URL;
	request: Request;
	locals: Record<string, unknown>;
	platform?: { req: IncomingMessage };
};

const eventOf = (path: string, route: string | null, req?: IncomingMessage): Event => ({
	route: { id: route },
	url: new URL(`http://localhost${path}`),
	request: new Request(`http://localhost${path}?token=must-not-leak`, { method: 'POST' }),
	locals: { user: { id: 'u_4932' } },
	...(req ? { platform: { req } } : {})
});

const errors = async () => {
	await client.flush(2000);
	return ingest.received
		.filter((r) => r.path === '/api/1/envelope/')
		.map((r) => JSON.parse(r.body.split('\n')[2]!) as Record<string, any>);
};

describe('handleError', () => {
	test("SvelteKit 3: the unknown error goes once, with the request and the handle's user", async () => {
		const handle = fitaHandle(client, {
			user: (event) => (event.locals?.['user'] as { id: string }).id
		});
		const handleError = fitaHandleError(client, ({ error }) => ({
			message: `sorry: ${(error as Error).message}`
		}));
		const event = eventOf('/orders/7', '/orders/[id]');
		let answer: unknown;
		await handle({
			event,
			resolve: async () => {
				const error = new Error('database timeout');
				answer = await handleError({ kind: 'unknown', error, event });
				// SvelteKit calls handleError once per error; a second call with the same error doesn't repeat it
				await handleError({ kind: 'unknown', error, event });
				return new Response('', { status: 500 });
			}
		});
		expect(answer).toEqual({ message: 'sorry: database timeout' });
		const sent = await errors();
		expect(sent).toHaveLength(1);
		expect(sent[0]).toMatchObject({
			exception: { values: [{ type: 'Error', value: 'database timeout' }] },
			user: { id: 'u_4932' },
			// the route, not the path: a token or an email in a segment (`/reset/<token>`) doesn't go out
			request: { method: 'POST', url: '/orders/[id]' },
			tags: { service: 'web' }
		});
		expect(JSON.stringify(sent[0])).not.toContain('must-not-leak');
		expect(JSON.stringify(sent[0])).not.toContain('/orders/7');
	});

	test("SvelteKit 3: the app's error(), the framework's (404) and validation don't go", async () => {
		const handleError = fitaHandleError(client);
		const event = eventOf('/x', null);
		for (const kind of ['app', 'framework', 'validation'] as const)
			expect(
				await handleError({ kind, error: { status: 404, message: 'Not Found' }, event })
			).toBeUndefined();
		expect(await errors()).toEqual([]);
	});

	test('SvelteKit 2: the error with a 5xx status goes; the 404 does not', async () => {
		const handleError = fitaHandleError(client);
		const event = eventOf('/x', null);
		await handleError({
			error: new Error('not here'),
			event,
			status: 404,
			message: 'Not Found'
		});
		await handleError({
			error: new Error('broken'),
			event,
			status: 500,
			message: 'Internal'
		});
		const sent = await errors();
		expect(sent.map((e) => e.exception.values[0].value)).toEqual(['broken']);
	});

	test("a handleError of the app that throws, or an input it can't read, never reaches SvelteKit", async () => {
		const handleError = fitaHandleError(client, () => {
			throw new Error('the app broke');
		});
		await expect(
			handleError({ kind: 'unknown', error: new Error('x'), event: eventOf('/', '/') })
		).rejects.toThrow('the app broke');
		const lenient = fitaHandleError(client);
		expect(await lenient(null as never)).toBeUndefined();
		expect(
			await lenient({ kind: 'unknown', error: 'a string', event: null } as never)
		).toBeUndefined();
	});

	test("without the app's hook, the unknown error's stack is printed, as SvelteKit's own hook does", async () => {
		const printed = vi.spyOn(console, 'error').mockImplementation(() => {});
		try {
			const handleError = fitaHandleError(client);
			const cause = new Error('database timeout');
			const error = new Error('gateway down', { cause });
			await handleError({ kind: 'unknown', error, event: eventOf('/', '/') });
			await handleError({
				kind: 'framework',
				error: { status: 404, message: 'x' },
				event: eventOf('/', null)
			});
			expect(printed.mock.calls).toEqual([[error.stack], [cause.stack]]);
		} finally {
			printed.mockRestore();
		}
	});
});

describe('handle', () => {
	test('the route id names the request in the request duration, through the Node request adapter-node gives', async () => {
		const handle = fitaHandle(client);
		const server = createServer((req, res) => {
			const route = req.url?.startsWith('/orders') ? '/orders/[id]' : null;
			void handle({
				event: eventOf(req.url ?? '/', route, req),
				resolve: async () => new Response('ok')
			}).then((r) => {
				res.statusCode = r.status;
				res.end();
			});
		});
		servers.push(server);
		await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
		const address = server.address() as { port: number };
		for (const path of ['/orders/1', '/orders/2', '/nowhere'])
			await (await fetch(`http://127.0.0.1:${address.port}${path}`)).text();
		await new Promise((r) => setTimeout(r, 30));
		await client.flush(2000);
		const routes = ingest.received
			.filter((r) => r.path === '/v1/metrics')
			.flatMap((r) => JSON.parse(r.body).resourceMetrics as any[])
			.flatMap((rm) => rm.scopeMetrics.flatMap((sm: any) => sm.metrics))
			.filter((m: any) => m.name === 'http.server.request.duration')
			.flatMap((m: any) => m.histogram.dataPoints)
			.map((p: any) => ({
				route: p.attributes.find((a: any) => a.key === 'http.route')?.value.stringValue,
				count: Number(p.count)
			}))
			.filter((p: any) => p.route);
		expect(routes).toEqual([{ route: '/orders/[id]', count: 2 }]);
	});

	test("the user from the app's function is the request's: the logs and flags inside carry it", async () => {
		const handle = fitaHandle(client, {
			user: (event) => (event.locals?.['user'] as { id: string }).id
		});
		await handle({
			event: eventOf('/', '/'),
			resolve: async () => {
				client.info('inside the request');
				return new Response('ok');
			}
		});
		await client.flush(2000);
		const logs = (await ingest.waitFor('/v1/logs')).flatMap(
			(r) => JSON.parse(r.body) as Record<string, unknown>[]
		);
		expect(logs).toEqual([
			expect.objectContaining({ message: 'inside the request', user_id: 'u_4932' })
		]);
	});

	test("first in `sequence`, before the app's handle that sets the user: what comes after carries the user", async () => {
		const handle = fitaHandle(client, {
			user: (event) => (event.locals['user'] as { id: string } | undefined)?.id
		});
		const handleError = fitaHandleError(client);
		const event = {
			...eventOf('/orders/7', '/orders/[id]'),
			locals: {} as Record<string, unknown>
		};
		const printed = vi.spyOn(console, 'error').mockImplementation(() => {});
		try {
			// `sequence(fitaHandle(…), auth)`: the app's own handle runs inside fitaHandle's `resolve`
			await handle({
				event,
				resolve: async (e) => {
					client.info('before the session is read');
					e.locals['user'] = { id: 'u_4932' };
					client.info('inside the request');
					client.track('order_viewed');
					await handleError({ kind: 'unknown', error: new Error('database timeout'), event: e });
					return new Response('', { status: 500 });
				}
			});
		} finally {
			printed.mockRestore();
		}
		const sent = await errors();
		expect(sent).toEqual([expect.objectContaining({ user: { id: 'u_4932' } })]);
		const logs = (await ingest.waitFor('/v1/logs')).flatMap(
			(r) => JSON.parse(r.body) as Record<string, unknown>[]
		);
		expect(logs.map((l) => [l['message'], l['user_id']])).toEqual([
			['before the session is read', undefined],
			['inside the request', 'u_4932']
		]);
		const events = (await ingest.waitFor('/v1/events')).flatMap(
			(r) => JSON.parse(r.body) as Record<string, unknown>[]
		);
		expect(events).toEqual([
			expect.objectContaining({ name: 'order_viewed', person_id: 'u_4932' })
		]);
	});

	test('a user function that returns a promise is awaited before the request goes on', async () => {
		const handle = fitaHandle(client, { user: async () => 'u_77' });
		await handle({
			event: eventOf('/', '/'),
			resolve: async () => {
				client.info('inside the request');
				return new Response('ok');
			}
		});
		await client.flush(2000);
		const logs = (await ingest.waitFor('/v1/logs')).flatMap(
			(r) => JSON.parse(r.body) as Record<string, unknown>[]
		);
		expect(logs).toEqual([
			expect.objectContaining({ message: 'inside the request', user_id: 'u_77' })
		]);
	});

	test("a user function that throws, or that returns nothing, doesn't stop the request", async () => {
		for (const user of [
			() => {
				throw new Error('no session');
			},
			() => undefined
		]) {
			const handle = fitaHandle(client, { user });
			const r = await handle({ event: eventOf('/', '/'), resolve: async () => new Response('ok') });
			expect(r.status).toBe(200);
		}
	});

	test("the app's error inside resolve reaches SvelteKit as it was", async () => {
		const handle = fitaHandle(client);
		await expect(
			handle({
				event: eventOf('/', '/'),
				resolve: async () => {
					throw new Error('the app threw');
				}
			})
		).rejects.toThrow('the app threw');
	});
});
