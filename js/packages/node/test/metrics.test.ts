// Metrics through the whole client: what goes out to `/v1/metrics`, when it goes out, and what doesn't.
import { createServer, type RequestListener, type Server } from 'node:http';
import { setTimeout as wait } from 'node:timers/promises';

import express from 'express';
import Fastify from 'fastify';
import { Hono } from 'hono';
import { routePath } from 'hono/route';
import Koa from 'koa';
import { afterEach, beforeEach, describe, expect, test } from 'vitest';

import { createClient } from '../src/client.ts';
import type { Fita, Options } from '../src/types.ts';
import { fitaFastify } from '../src/fastify.ts';
import { fitaHono } from '../src/hono.ts';
import { fitaKoa } from '../src/koa.ts';
import { fakeIngest, type FakeIngest } from './server.ts';

const KEY = 'fita_br_sec_test1234567890';
const DURATION = 'http.server.request.duration';

let ingest: FakeIngest;
let client: Fita;
let warnings: string[];
let servers: Server[];

const quiet = () =>
	({
		debug() {},
		log() {},
		info() {},
		error() {},
		warn: (...args: unknown[]) => warnings.push(args.map(String).join(' '))
	}) as unknown as Console;

function start(o: Options = {}, metricsIntervalMs?: number): Fita {
	client = createClient({ console: quiet(), ...(metricsIntervalMs ? { metricsIntervalMs } : {}) });
	client.init({
		key: KEY,
		host: ingest.url,
		console: false,
		flushOnExit: false,
		captureUncaught: false,
		service: 'shop',
		...o
	});
	return client;
}

type Flat = {
	name: string;
	kind: string;
	unit: string;
	labels: Record<string, string>;
	point: Record<string, any>;
	resource: Record<string, string>;
};
const attrs = (list: { key: string; value: { stringValue: string } }[]) =>
	Object.fromEntries(list.map((a) => [a.key, a.value.stringValue]));

/** Every point that arrived, without OTLP's nesting. */
function sent(): Flat[] {
	return ingest.received
		.filter((r) => r.path === '/v1/metrics')
		.flatMap((r) => JSON.parse(r.body).resourceMetrics as any[])
		.flatMap((rm) =>
			(rm.scopeMetrics as any[]).flatMap((sm) =>
				(sm.metrics as any[]).flatMap((m) => {
					const kind = ['gauge', 'sum', 'histogram'].find((k) => m[k])!;
					return (m[kind].dataPoints as any[]).map((point) => ({
						name: m.name,
						kind,
						unit: m.unit ?? '',
						labels: attrs(point.attributes),
						point: { ...point, ...m[kind] },
						resource: attrs(rm.resource.attributes)
					}));
				})
			)
		);
}
const named = (name: string) => sent().filter((p) => p.name === name);

async function listen(handler: unknown): Promise<string> {
	const server = createServer(handler as RequestListener);
	servers.push(server);
	await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
	const address = server.address();
	return `http://127.0.0.1:${typeof address === 'object' && address ? address.port : 0}`;
}

beforeEach(async () => {
	for (const name of Object.keys(process.env))
		if (name.startsWith('FITA_')) delete process.env[name];
	warnings = [];
	servers = [];
	ingest = await fakeIngest();
});
afterEach(async () => {
	await client?.close(500);
	for (const server of servers) server.close();
	await ingest.close();
});

describe('fita.metric', () => {
	test('a thousand calls become one point, with the sum as a delta, the service and the key in the header', async () => {
		start({ release: '2.14.1' });
		for (let i = 0; i < 1000; i++)
			client.metric('orders', 1, { gateway: 'pix' }, { type: 'counter' });
		expect(await client.flush(2000)).toBe(true);
		const [request] = ingest.received.filter((r) => r.path === '/v1/metrics');
		expect(request!.headers.authorization).toBe(`Bearer ${KEY}`);
		const points = sent();
		expect(points).toHaveLength(1);
		expect(points[0]).toMatchObject({
			name: 'orders',
			kind: 'sum',
			labels: { gateway: 'pix' },
			point: { asDouble: 1000, aggregationTemporality: 1, isMonotonic: true },
			resource: {
				'service.name': 'shop',
				'deployment.environment.name': 'production',
				'service.version': '2.14.1'
			}
		});
		const { startTimeUnixNano, timeUnixNano } = points[0]!.point;
		expect(Number(timeUnixNano) / 1e6).toBeCloseTo(Date.now(), -4);
		expect(BigInt(startTimeUnixNano) <= BigInt(timeUnixNano)).toBe(true);
	});

	test('goes out by itself at the interval, and the next period starts over', async () => {
		start({ metrics: 'app' }, 60);
		client.metric('queue', 3);
		await ingest.waitFor('/v1/metrics');
		client.metric('orders', 2, {}, { type: 'counter' });
		await ingest.waitFor('/v1/metrics', 2);
		expect(sent().map((p) => [p.name, p.point['asDouble']])).toEqual([
			['queue', 3],
			['orders', 2]
		]);
	});

	test('the user and the flag do not become labels, and the password does not go out', async () => {
		start();
		client.withUser('u_4932', () =>
			client.metric('logins', 1, { password: 'must-not-leak', customer: '529.982.247-25' })
		);
		await client.flush(2000);
		expect(named('logins')[0]!.labels).toEqual({ customer: '[redacted]', password: '[redacted]' });
		expect(JSON.stringify(ingest.received)).not.toContain('must-not-leak');
	});

	test('with Fita unreachable, the point waits in the queue and arrives later', async () => {
		start({ metrics: 'app' });
		ingest.status['/v1/metrics'] = 503;
		client.metric('queue', 3);
		expect(await client.flush(200)).toBe(false);
		delete ingest.status['/v1/metrics'];
		await wait(1100);
		expect(await client.flush(2000)).toBe(true);
		expect(named('queue').at(-1)!.point['asDouble']).toBe(3);
	});

	test('never throws, not even when off, and warns about what did not go', async () => {
		createClient({ console: quiet() }).metric('queue', 1);
		start();
		const hostile = Object.defineProperty({}, 'x', {
			enumerable: true,
			get() {
				throw new Error('getter');
			}
		});
		client.metric('a', 1, hostile);
		client.metric('b', 'x' as never);
		client.metric(undefined as never, 1);
		expect(warnings.some((w) => w.includes('"b" came without a number'))).toBe(true);
	});
});

describe('what turns on', () => {
	test("off sends nothing, not even the app's own", async () => {
		start({ metrics: 'off' });
		client.metric('queue', 1);
		await client.close(1000);
		expect(sent()).toEqual([]);
	});

	test('app sends only those from fita.metric, and the environment variable wins over the code', async () => {
		process.env['FITA_METRICS'] = 'app';
		start({ metrics: 'all' });
		client.metric('queue', 1);
		const url = await listen((_q: unknown, res: any) => res.end());
		await fetch(url);
		await client.close(1000);
		expect(sent().map((p) => p.name)).toEqual(['queue']);
	});

	test('the public key does not send metrics', async () => {
		start({ key: 'fita_br_pub_test1234567890' });
		client.metric('queue', 1);
		await client.close(1000);
		expect(ingest.received.some((r) => r.path === '/v1/metrics')).toBe(false);
	});

	test('in development, nothing goes out', async () => {
		start({ env: 'development' });
		client.metric('queue', 1);
		await client.close(1000);
		expect(ingest.received.some((r) => r.path === '/v1/metrics')).toBe(false);
	});
});

describe('the process metrics', () => {
	const GAUGES: [string, string][] = [
		['process.cpu.utilization', '1'],
		['process.memory.usage', 'By'],
		['v8js.memory.heap.used', 'By'],
		['nodejs.eventloop.utilization', '1'],
		['nodejs.eventloop.delay.p99', 's']
	];

	test("go at the interval and on close, with OpenTelemetry's names and units", async () => {
		start();
		globalThis.gc?.();
		await wait(60);
		await client.close(2000);
		for (const [name, unit] of GAUGES) {
			const points = named(name);
			expect(points, name).toHaveLength(1);
			expect(points[0]).toMatchObject({ kind: 'gauge', unit, labels: {} });
		}
		const value = (name: string) => named(name)[0]!.point['asDouble'] as number;
		expect(value('process.memory.usage')).toBeGreaterThan(10_000_000);
		expect(value('process.cpu.utilization')).toBeLessThanOrEqual(1);
		// the event loop wasn't blocked: the delay doesn't count the measurement's own clock
		expect(value('nodejs.eventloop.delay.p99')).toBeLessThan(0.02);
	});

	test("the app's flush does not send them: in a function, they would go out on every call", async () => {
		start();
		client.metric('queue', 1);
		await client.flush(2000);
		expect(
			sent()
				.filter((p) => !p.name.startsWith('v8js.gc'))
				.map((p) => p.name)
		).toEqual(['queue']);
	});

	test('in a function (Lambda, Vercel…), neither the process metrics nor the host name', async () => {
		process.env['AWS_LAMBDA_FUNCTION_NAME'] = 'charge';
		try {
			start();
			client.metric('queue', 1);
			await client.close(2000);
		} finally {
			delete process.env['AWS_LAMBDA_FUNCTION_NAME'];
		}
		expect(sent().map((p) => p.name)).toEqual(['queue']);
		expect(sent()[0]!.resource).not.toHaveProperty('host.name');
	});
});

describe('the request metrics', () => {
	const requests = async () => {
		await wait(30);
		await client.flush(2000);
		// the fake ingestion lives in this process: its requests (no route, 200 and 202) are left out
		return named(DURATION)
			.map((p) => ({ ...p.labels, count: p.point['count'] }))
			.filter(
				(p: Record<string, unknown>) =>
					p['http.route'] || !String(p['http.response.status_code']).startsWith('20')
			);
	};

	test("the health probe, the metrics scrape and the app's own path don't count; FITA_TRACE_ROUTINE=true counts them", async () => {
		const route = (keep: boolean) => async () => {
			start({ ignorePaths: ['/saude'], ...(keep ? { traceRoutine: true } : {}) });
			const app = express();
			for (const path of ['/healthz', '/saude', '/metrics', '/orders'])
				app.get(path, (_req, res) => void res.send('ok'));
			const url = await listen(app);
			for (const path of ['/healthz', '/saude', '/metrics?x=1', '/orders'])
				await (await fetch(url + path)).text();
			const routes = (await requests()).map((p) => (p as Record<string, unknown>)['http.route']);
			await client.close(500);
			ingest.received.length = 0;
			return routes;
		};
		expect(await route(false)()).toEqual(['/orders']);
		expect((await route(true)()).sort()).toEqual(['/healthz', '/metrics', '/orders', '/saude']);
	});

	test("the site's static files and a framework's build don't count; `ignoreStaticAssets: false` counts them", async () => {
		const route = (keep: boolean) => async () => {
			start(keep ? { ignoreStaticAssets: false } : {});
			const app = express();
			for (const path of ['/favicon.ico', '/_app/immutable/nodes/:file', '/orders'])
				app.get(path, (_req, res) => void res.send('ok'));
			const url = await listen(app);
			for (const path of ['/favicon.ico', '/_app/immutable/nodes/5.XZ.js', '/orders'])
				await (await fetch(url + path)).text();
			const routes = (await requests()).map((p) => (p as Record<string, unknown>)['http.route']);
			await client.close(500);
			ingest.received.length = 0;
			return routes;
		};
		expect(await route(false)()).toEqual(['/orders']);
		expect((await route(true)()).sort()).toEqual([
			'/_app/immutable/nodes/:file',
			'/favicon.ico',
			'/orders'
		]);
	});

	test('Express: the duration in seconds, by route, method and status', async () => {
		start();
		const app = express();
		app.get('/orders/:id', async (_req, res) => {
			await wait(30);
			res.send('ok');
		});
		const shops = express.Router({ mergeParams: true });
		shops.get('/checkout', (_req, res) => void res.send('ok'));
		app.use('/shops/:shop', shops);
		const url = await listen(app);
		for (const path of ['/orders/1', '/orders/2?token=x', '/shops/88231/checkout', '/nothing/9'])
			await (await fetch(url + path)).text();
		expect(await requests()).toEqual([
			{
				'http.request.method': 'GET',
				'http.route': '/orders/:id',
				'http.response.status_code': '200',
				count: 2
			},
			{
				'http.request.method': 'GET',
				'http.route': '/shops/:shop/checkout',
				'http.response.status_code': '200',
				count: 1
			},
			{ 'http.request.method': 'GET', 'http.response.status_code': '404', count: 1 }
		]);
		const orders = named(DURATION).find((p) => p.labels['http.route'] === '/orders/:id');
		expect(orders).toMatchObject({ kind: 'histogram', unit: 's' });
		expect(orders!.point['sum']).toBeGreaterThan(0.055);
		expect(orders!.point['sum']).toBeLessThan(2);
		expect(JSON.stringify(sent())).not.toContain('88231');
	});

	// `baseUrl` is the path already filled in: an email in place of an id went as a label, one per user
	test('Express: what is in the address of a mounted router never becomes a label', async () => {
		start();
		const app = express();
		const people = express.Router({ mergeParams: true });
		people.get('/orders', (_req, res) => void res.send('ok'));
		people.get('/', (_req, res) => void res.send('ok'));
		people.get('/error', () => {
			throw new Error('broke');
		});
		const shop = express();
		shop.use('/checkout/:name', people);
		app.use('/u/:email', people);
		app.use('/api/v1', express.Router().use('/u/:who', people));
		app.use(/^\/x\/[^/]+/, people);
		app.use('/shop/:shop', shop);
		app.use(
			(_e: unknown, _q: unknown, res: express.Response, _n: unknown) => void res.sendStatus(500)
		);
		const url = await listen(app);
		for (const path of [
			'/u/ana@example.com/orders',
			'/u/ana%40example.com/?token=x',
			'/u/john-doe/error',
			'/api/v1/u/ana@example.com/orders',
			'/x/ana@example.com/orders',
			'/shop/ana@example.com/checkout/john-doe/orders'
		])
			await (await fetch(url + path)).text();
		expect((await requests()).map((r: any) => r['http.route']).sort()).toEqual([
			'/api/v1/u/:who/orders',
			// the router mounted by expression: with no template, that part doesn't go
			'/orders',
			'/shop/:shop/checkout/:name/orders',
			'/u/:email',
			'/u/:email/error',
			'/u/:email/orders'
		]);
		expect(JSON.stringify(sent())).not.toMatch(/ana|john/);
	});

	test('Express 4, and 5 without the template kept: the one in 4 comes from its expression, and what is not known does not go', async () => {
		start();
		const route = { path: '/orders' };
		const handle = { stack: [{ route }] };
		const end = '\\/?(?=\\/|$)';
		const layers: Record<string, unknown> = {
			// what path-to-regexp 0.1 makes of '/u/:email' and of '/api/v1.0'
			'/u/ana@example.com/orders': {
				handle,
				regexp: new RegExp(`^/u(?:/([^/]+?))${end}`, 'i'),
				keys: [{ name: 'email' }]
			},
			'/api/v1.0/orders': { handle, regexp: new RegExp(`^/api/v1\\.0${end}`, 'i'), keys: [] },
			// mounted by expression, with and without a group
			'/x/ana@example.com/orders': { handle, regexp: /^\/x\/[^/]+/, keys: [] },
			'/y/ana@example.com/orders': {
				handle,
				regexp: new RegExp(`^/y/(.+?)${end}`),
				keys: [{ name: 0 }]
			},
			// the router from before 2.3: functions only
			'/z/ana@example.com/orders': { handle, matchers: [] }
		};
		const url = await listen((req: any, res: any) => {
			const stack = [layers[req.url]];
			Object.assign(req, { originalUrl: req.url, route, app: { _router: { stack } } });
			res.end('ok');
		});
		for (const path of Object.keys(layers)) await (await fetch(url + path)).text();
		expect((await requests()).map((r: any) => [r['http.route'], r.count]).sort()).toEqual([
			['/api/v1.0/orders', 1],
			['/orders', 3],
			['/u/:email/orders', 1]
		]);
	});

	test('the client gave up before the response: it counts, without a status', async () => {
		start();
		const url = await listen(() => {});
		await fetch(url, { signal: AbortSignal.timeout(50) }).catch(() => {});
		expect(await requests()).toEqual([{ 'http.request.method': 'GET', count: 1 }]);
	});

	test("Fastify, Koa and Hono: the route comes from each one's integration", async () => {
		start();
		const fastify = Fastify();
		await fastify.register(fitaFastify(client));
		fastify.get('/f/:id', () => 'ok');
		await fastify.ready();
		const koa = new Koa();
		koa.use(fitaKoa(client));
		koa.use((ctx) => {
			// what @koa/router puts in the context
			(ctx as unknown as Record<string, unknown>)['_matchedRoute'] = '/k/:id';
			ctx.body = 'ok';
		});
		const hono = new Hono();
		hono.use(fitaHono(client, { routePath }));
		hono.get('/h/:id', (c) => c.text('ok'));
		const viaNode: RequestListener = (incoming, res) =>
			void (async () => {
				const answer = await hono.request(incoming.url!, {}, { incoming });
				res.writeHead(answer.status).end(await answer.text());
			})();
		for (const [handler, path] of [
			[(req: any, res: any) => fastify.routing(req, res), '/f/1'],
			[koa.callback(), '/k/1'],
			[viaNode, '/h/1'],
			[viaNode, '/nothing']
		] as const)
			await (await fetch((await listen(handler)) + path)).text();
		expect((await requests()).map((r: any) => r['http.route'])).toEqual([
			'/f/:id',
			'/k/:id',
			'/h/:id',
			undefined
		]);
	});

	test('Next: the route Next matched, from what it leaves on the Node request; its own 404 page is no route', async () => {
		start();
		// what `next start` leaves on the request (`NextInternalRequestMeta`), read only when the response closes
		const META = Symbol.for('NextInternalRequestMeta');
		const pages: Record<string, string> = {
			'/orders/7': '/orders/[id]',
			'/nowhere': '/_not-found'
		};
		const url = await listen((req: any, res: any) => {
			const pathname = pages[req.url];
			req[META] = {
				invokePath: req.url,
				...(pathname ? { match: { definition: { pathname } } } : {})
			};
			res.statusCode = pathname === '/_not-found' ? 404 : 200;
			res.end();
		});
		for (const path of ['/orders/7', '/nowhere', '/plain']) await (await fetch(url + path)).text();
		expect(
			(await requests()).map((r: any) => [r['http.route'], r['http.response.status_code']])
		).toEqual([
			['/orders/[id]', '200'],
			[undefined, '404']
		]);
	});

	test('after close, later requests are not measured', async () => {
		start();
		const url = await listen((_q: unknown, res: any) => res.end());
		await client.close(1000);
		const before = ingest.received.length;
		await fetch(url);
		await wait(50);
		expect(ingest.received.length).toBe(before);
	});
});
