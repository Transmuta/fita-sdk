// `@fita-sh/node/nuxt`: the Nitro plugin, on a real Node server, with a Nitro app that does what Nitro 2 does around
// a request: the h3 app's handler runs it (the router puts the matched route in `event.context.matchedRoute`), the
// error h3 caught goes to the `error` hook outside that handler, and `beforeResponse` runs before the answer. The
// whole app, built and served by Nuxt, is in e2e/nuxt.
import { createServer, type IncomingMessage, type Server, type ServerResponse } from 'node:http';
import { afterEach, beforeEach, describe, expect, test } from 'vitest';

import { createClient } from '../src/client.ts';
import { fitaNitro, fitaNuxtPage, PAGE_ROUTE, type H3Event, type NitroApp } from '../src/nuxt.ts';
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

type Route = { path: string; run: (event: H3Event) => unknown };

/** What Nitro 2 does around a request, enough for the plugin: its hooks, the h3 app and the Node listener. */
function nitro(routes: Route[]) {
	const hooks: Record<string, ((...args: any[]) => unknown)[]> = {};
	const call = async (name: string, ...args: unknown[]) => {
		for (const fn of hooks[name] ?? []) await fn(...args);
	};
	const app = {
		hooks: {
			hook: (name: string, fn: (...args: any[]) => unknown) => (hooks[name] ??= []).push(fn)
		},
		h3App: {
			handler: async (event: H3Event & { path: string }) => {
				const route = routes.find((r) =>
					new RegExp(`^${r.path.replace(/:\w+|\*\*/g, '[^?]+')}$`).test(event.path.split('?')[0]!)
				);
				if (!route)
					throw Object.assign(new Error('Page not found'), { statusCode: 404, unhandled: false });
				(event.context as Record<string, unknown>)['matchedRoute'] = { path: route.path };
				return route.run(event);
			}
		}
	};
	const listener = async (req: IncomingMessage, res: ServerResponse) => {
		const event = { method: req.method, path: req.url!, context: {}, node: { req, res } };
		try {
			const body = await app.h3App.handler(event);
			await call('beforeResponse', event, { body });
			res.end(String(body));
		} catch (thrown) {
			// h3 wraps what isn't its own error, marks it unhandled, and the hook runs outside the handler
			const error =
				typeof (thrown as { statusCode?: unknown }).statusCode === 'number'
					? thrown
					: Object.assign(new Error((thrown as Error).message, { cause: thrown }), {
							statusCode: 500,
							unhandled: true
						});
			await call('error', error, { event, tags: ['request'] });
			// Nuxt's error handler answers by itself (`event.handled`): h3 then skips `beforeResponse`
			res.statusCode = (error as { statusCode: number }).statusCode;
			res.end();
		}
	};
	return { app: app as NitroApp, hooks, call, listener };
}

async function serve(listener: (req: IncomingMessage, res: ServerResponse) => unknown) {
	const server = createServer((req, res) => void listener(req, res));
	servers.push(server);
	await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
	const { port } = server.address() as { port: number };
	return async (path: string, init?: RequestInit) => {
		const r = await fetch(`http://127.0.0.1:${port}${path}`, init);
		await r.text();
		return r.status;
	};
}

const errors = async () => {
	await client.flush(2000);
	return ingest.received
		.filter((r) => r.path === '/api/1/envelope/')
		.map((r) => JSON.parse(r.body.split('\n')[2]!) as Record<string, any>);
};

const routesOfMetrics = async () => {
	await new Promise((r) => setTimeout(r, 30));
	await client.flush(2000);
	return ingest.received
		.filter((r) => r.path === '/v1/metrics')
		.flatMap((r) => JSON.parse(r.body).resourceMetrics as any[])
		.flatMap((rm) => rm.scopeMetrics.flatMap((sm: any) => sm.metrics))
		.filter((m: any) => m.name === 'http.server.request.duration')
		.flatMap((m: any) => m.histogram.dataPoints)
		.map((p: any) => ({
			route: p.attributes.find((a: any) => a.key === 'http.route')?.value.stringValue,
			count: Number(p.count)
		}));
};

describe('the error hook', () => {
	test('the error the route threw goes once, as unhandled, with the method and the matched route', async () => {
		const n = nitro([
			{
				path: '/api/orders/:id',
				run: () => {
					throw new TypeError('database timeout');
				}
			}
		]);
		fitaNitro(client, n.app);
		const get = await serve(n.listener);
		expect(await get('/api/orders/88231?token=must-not-leak', { method: 'POST' })).toBe(500);
		const sent = await errors();
		expect(sent).toHaveLength(1);
		expect(sent[0]!['exception'].values.at(-1)).toMatchObject({
			type: 'TypeError',
			value: 'database timeout',
			mechanism: { type: 'nuxt', handled: false }
		});
		expect(sent[0]!['request']).toEqual({ method: 'POST', url: '/api/orders/:id' });
		expect(JSON.stringify(sent)).not.toContain('88231');
	});

	test("the app's 3xx and 4xx are answers; a 500 it threw on purpose, and h3's unhandled, are failures", async () => {
		const n = nitro([]);
		fitaNitro(client, n.app);
		const event = { method: 'GET', context: {} };
		await n.call('error', Object.assign(new Error('Not found'), { statusCode: 404 }), { event });
		await n.call('error', Object.assign(new Error('Moved'), { statusCode: 302 }), { event });
		await n.call('error', Object.assign(new Error('Down'), { statusCode: 503 }), { event });
		const same = Object.assign(new Error('Bad'), { statusCode: 400, unhandled: true });
		await n.call('error', same, { event });
		await n.call('error', same, { event });
		expect((await errors()).map((e) => e['exception'].values.at(-1).value).sort()).toEqual([
			'Bad',
			'Down'
		]);
	});

	test("the pages' catch-all is no route; the page's own, from fitaNuxtPage, is", async () => {
		const n = nitro([]);
		fitaNitro(client, n.app);
		await n.call('error', new Error('render'), {
			event: { method: 'GET', context: { matchedRoute: { path: '/**' } } }
		});
		await n.call('error', new Error('page'), {
			event: {
				method: 'GET',
				context: { matchedRoute: { path: '/**' }, [PAGE_ROUTE]: '/orders/:id()' }
			}
		});
		// h3 2 names it `route`, and has the method on the request
		await n.call('error', new Error('h3 2'), {
			event: { req: { method: 'PUT' }, context: { matchedRoute: { route: '/api/x/:id' } } }
		});
		// the process's own error (Nitro traps the uncaught ones) has no event
		await n.call('error', new Error('process'), { type: 'uncaughtException' });
		// errors go several at a time, and may arrive out of order
		const sent = Object.fromEntries(
			(await errors()).map((e) => [e['exception'].values.at(-1).value, e['request'] ?? null])
		);
		expect(sent).toEqual({
			render: { method: 'GET' },
			page: { method: 'GET', url: '/orders/:id()' },
			'h3 2': { method: 'PUT', url: '/api/x/:id' },
			process: null
		});
	});
});

describe('the route and the user', () => {
	test('the matched route names the request in the request duration, also when it failed, and the catch-all does not', async () => {
		const n = nitro([
			{ path: '/api/orders/:id', run: () => 'ok' },
			{
				path: '/api/boom/:id',
				run: () => {
					throw new Error('boom');
				}
			},
			{ path: '/**', run: () => '<html>' }
		]);
		fitaNitro(client, n.app);
		const get = await serve(n.listener);
		for (const path of ['/api/orders/1', '/api/orders/2', '/shop/7'])
			expect(await get(path)).toBe(200);
		expect(await get('/api/boom/3')).toBe(500);
		// the fake ingest's own requests are measured too, without a route
		expect((await routesOfMetrics()).filter((p) => p.route)).toEqual([
			{ route: '/api/orders/:id', count: 2 },
			{ route: '/api/boom/:id', count: 1 }
		]);
	});

	test("the user from the app's function, even a promise, is the request's: its logs and errors carry it", async () => {
		const n = nitro([
			{
				path: '/api/me',
				run: () => {
					client.info('inside the request');
					return 'ok';
				}
			},
			{
				path: '/api/boom',
				run: () => {
					throw new Error('boom');
				}
			}
		]);
		fitaNitro(client, n.app, {
			user: async (event) => {
				const cookie = (event.node?.req as IncomingMessage).headers.cookie ?? '';
				return /session=(\w+)/.exec(cookie)?.[1];
			}
		});
		const get = await serve(n.listener);
		const headers = { cookie: 'session=u_4932' };
		expect(await get('/api/me', { headers })).toBe(200);
		expect(await get('/api/boom', { headers })).toBe(500);
		expect(await get('/api/me')).toBe(200);
		await client.flush(2000);
		const logs = (await ingest.waitFor('/v1/logs')).flatMap(
			(r) => JSON.parse(r.body) as Record<string, unknown>[]
		);
		expect(logs.map((l) => l['user_id'] ?? null)).toEqual(['u_4932', null]);
		const [boom] = await errors();
		expect(boom!['user']).toEqual({ id: 'u_4932' });
	});

	test("a user function that throws, or returns nothing, doesn't stop the request, and h3's own keys stay", async () => {
		for (const user of [
			() => {
				throw new Error('no session');
			},
			async () => null,
			() => ''
		]) {
			const n = nitro([{ path: '/', run: () => 'ok' }]);
			const original = n.app.h3App!.handler!;
			Object.assign(original, { __resolve__: 'kept' });
			fitaNitro(client, n.app, { user });
			expect(n.app.h3App!.handler).not.toBe(original);
			expect((n.app.h3App!.handler as unknown as { __resolve__: string }).__resolve__).toBe('kept');
			const get = await serve(n.listener);
			expect(await get('/')).toBe(200);
		}
	});

	test('without user, the handler stays as it was; a Nitro app without hooks or h3 takes nothing and breaks nothing', () => {
		const n = nitro([]);
		const original = n.app.h3App!.handler;
		fitaNitro(client, n.app);
		expect(n.app.h3App!.handler).toBe(original);
		expect(Object.keys(n.hooks).sort()).toEqual(['beforeResponse', 'error']);
		expect(() => fitaNitro(client, {}, { user: () => 'u' })).not.toThrow();
		expect(() => fitaNitro(client, null as never)).not.toThrow();
		const throwing = {
			get hooks(): never {
				throw new Error('x');
			}
		};
		expect(() => fitaNitro(client, throwing as never)).not.toThrow();
	});
});

describe('fitaNuxtPage', () => {
	test("the page's route goes on the request, from the router, as it changes, without vue-router's empty pattern", () => {
		const context: Record<string | symbol, unknown> = {};
		const route = { value: { matched: [{ path: '/' }, { path: '/orders/:id()' }] } };
		let after: () => void = () => {};
		let rendered: () => void = () => {};
		fitaNuxtPage({
			ssrContext: { event: { context } },
			$router: { currentRoute: route, afterEach: (fn) => (after = fn) },
			hook: (_name, fn) => (rendered = fn)
		});
		expect(context[PAGE_ROUTE]).toBe('/orders/:id');
		route.value = { matched: [{ path: '/:slug(.*)*' }] };
		after();
		expect(context[PAGE_ROUTE]).toBe('/:slug(.*)*');
		route.value = { matched: [{ path: '/shop' }] };
		rendered();
		expect(context[PAGE_ROUTE]).toBe('/shop');
	});

	test('in the browser (no SSR context), without a router, or with a route it cannot read, it does nothing', () => {
		expect(() => fitaNuxtPage({})).not.toThrow();
		expect(() => fitaNuxtPage(null as never)).not.toThrow();
		const context: Record<string | symbol, unknown> = {};
		fitaNuxtPage({
			ssrContext: { event: { context } },
			$router: { currentRoute: { value: { matched: [] } } }
		});
		expect(context).toEqual({});
	});
});
