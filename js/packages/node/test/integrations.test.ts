// The integrations against the real libraries (test-only dependencies): the logs from pino, winston and bunyan, and
// the 500 from Express, Fastify, Koa, Hono and Nest, only once and with the request's user and flags.
import 'reflect-metadata';

import { createServer, type IncomingMessage, type Server, type ServerResponse } from 'node:http';
import { Writable } from 'node:stream';

import { Controller, Get, HttpException, Module } from '@nestjs/common';
import { NestFactory } from '@nestjs/core';
import bunyan from 'bunyan';
import express from 'express';
import Fastify from 'fastify';
import { Hono } from 'hono';
import { HTTPException } from 'hono/http-exception';
import { routePath } from 'hono/route';
import Koa from 'koa';
import pino from 'pino';
import winston from 'winston';
import { afterEach, beforeEach, describe, expect, test } from 'vitest';

import { createClient } from '../src/client.ts';
import type { Fita } from '../src/types.ts';
import { fitaBunyan } from '../src/bunyan.ts';
import { fitaErrorHandler } from '../src/express.ts';
import { fitaFastify } from '../src/fastify.ts';
import { fitaHono } from '../src/hono.ts';
import { fita } from '../src/index.ts';
import { fitaKoa } from '../src/koa.ts';
import { FitaExceptionFilter } from '../src/nest.ts';
import { fitaOnRequestError } from '../src/next.ts';
import { fitaPino } from '../src/pino.ts';
import { fitaWinston } from '../src/winston.ts';
import { fakeIngest, type FakeIngest } from './server.ts';

const KEY = 'fita_br_sec_test1234567890';

let ingest: FakeIngest;
let client: Fita;
let servers: Server[];

const everyone = { who: { kind: 'everyone' }, percent: 100, split: { on: 100 } };
const toggle = (key: string) => ({
	key,
	kind: 'toggle',
	variants: [
		{ key: 'off', value: 'false' },
		{ key: 'on', value: 'true' }
	],
	fallback: 'off',
	on: true,
	rules: [everyone],
	rest: 'off'
});

const quiet = { debug() {}, log() {}, info() {}, warn() {}, error() {} } as unknown as Console;

async function start(target: Fita = createClient({ console: quiet })): Promise<Fita> {
	client = target;
	ingest.rules = [toggle('new-checkout')];
	client.init({
		key: KEY,
		host: ingest.url,
		console: false,
		flushOnExit: false,
		captureUncaught: false,
		service: 'shop',
		logLevel: 'debug'
	});
	await client.ready(2000);
	return client;
}

async function logs(): Promise<Record<string, unknown>[]> {
	await client.flush(2000);
	return ingest.received
		.filter((r) => r.path === '/v1/logs')
		.flatMap((r) => JSON.parse(r.body) as Record<string, unknown>[]);
}

async function errors(): Promise<Record<string, any>[]> {
	await client.flush(2000);
	// wait a little longer: a second send of the same error would arrive here
	await new Promise((r) => setTimeout(r, 100));
	return ingest.received
		.filter((r) => r.path === '/api/1/envelope/')
		.map((r) => JSON.parse(r.body.split('\n')[2]!) as Record<string, any>);
}

/** The error with this mechanism: they are sent several at once, and may arrive out of order. */
const errorBy = (got: Record<string, any>[], mechanism: string): Record<string, any> => {
	const found = got.find((event) => event.exception.values.at(-1).mechanism.type === mechanism);
	if (!found) throw new Error(`no error with the mechanism ${mechanism}`);
	return found;
};

type Handler = (req: IncomingMessage, res: ServerResponse) => void;

async function listen(handler: unknown): Promise<string> {
	const server = createServer(handler as Handler);
	servers.push(server);
	await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
	const address = server.address();
	return `http://127.0.0.1:${typeof address === 'object' && address ? address.port : 0}`;
}

beforeEach(async () => {
	for (const name of Object.keys(process.env))
		if (name.startsWith('FITA_')) delete process.env[name];
	ingest = await fakeIngest();
	servers = [];
});

afterEach(async () => {
	await client?.close(500);
	for (const server of servers) server.close();
	await ingest.close();
});

describe('the loggers', () => {
	test('pino: the log goes to Fita and to where it went before, with the user and the level', async () => {
		await start();
		const lines: string[] = [];
		const stdout = new Writable({
			write(chunk, _encoding, done) {
				lines.push(String(chunk));
				done();
			}
		});
		const log = pino(
			{ level: 'debug' },
			pino.multistream([
				{ stream: stdout, level: 'debug' },
				{ stream: fitaPino(client), level: 'debug' }
			])
		);
		client.withUser('u_4932', () => {
			log.info({ order: 88231, password: 'must-not-leak' }, 'charging order');
			log.error(new Error('gateway down'));
			log.debug('detail');
			log.fatal('went down');
		});
		expect(lines).toHaveLength(4);
		const got = await logs();
		expect(got.map((l) => [l['level'], l['message'], l['logger']])).toEqual([
			['info', 'charging order', 'pino'],
			['error', 'gateway down', 'pino'],
			['debug', 'detail', 'pino'],
			['error', 'went down', 'pino']
		]);
		expect(got[0]).toMatchObject({ order: 88231, password: '[redacted]', user_id: 'u_4932' });
		expect(got[1]!['err']).toMatchObject({ type: 'Error', message: 'gateway down' });
		expect(got[0]).not.toHaveProperty('pid');
		expect(got[0]).not.toHaveProperty('hostname');
	});

	test('winston: one more transport, with the fields and the level without color', async () => {
		await start();
		const seen: unknown[] = [];
		const log = winston.createLogger({
			level: 'debug',
			format: winston.format.combine(
				winston.format.errors({ stack: true }),
				winston.format.colorize(),
				winston.format.json()
			),
			transports: [
				new winston.transports.Stream({
					stream: new Writable({
						objectMode: true,
						write(info, _encoding, done) {
							seen.push(info);
							done();
						}
					})
				}),
				fitaWinston({}, client)
			]
		});
		client.withUser('u_4932', () => {
			log.info('charging order', { order: 88231, cpf: '529.982.247-25' });
			log.warn('slow');
			log.error(new Error('gateway down'));
			log.debug('detail');
		});
		const got = await logs();
		expect(seen).toHaveLength(4);
		expect(got.map((l) => [l['level'], l['message'], l['logger']])).toEqual([
			['info', 'charging order', 'winston'],
			['warn', 'slow', 'winston'],
			['error', 'gateway down', 'winston'],
			['debug', 'detail', 'winston']
		]);
		expect(got[0]).toMatchObject({ order: 88231, cpf: '[redacted]', user_id: 'u_4932' });
		expect(String(got[2]!['stack'])).toContain('gateway down');
	});

	test("winston: the transport's level limits what goes", async () => {
		await start();
		const log = winston.createLogger({
			level: 'debug',
			transports: [fitaWinston({ level: 'warn' }, client)]
		});
		log.info('stays');
		log.error('goes');
		expect((await logs()).map((l) => l['message'])).toEqual(['goes']);
	});

	test('bunyan: as a raw stream and as a plain stream', async () => {
		await start();
		const raw = bunyan.createLogger({
			name: 'shop',
			streams: [{ type: 'raw', stream: fitaBunyan(client), level: 'debug' }]
		});
		const text = bunyan.createLogger({
			name: 'shop',
			streams: [{ stream: fitaBunyan(client), level: 'info' }]
		});
		client.withUser('u_4932', () => {
			raw.info({ order: 88231 }, 'charging order');
			raw.error(new Error('gateway down'), 'failed');
			text.warn('slow');
		});
		const got = await logs();
		expect(got.map((l) => [l['level'], l['message'], l['logger']])).toEqual([
			['info', 'charging order', 'bunyan'],
			['error', 'failed', 'bunyan'],
			['warn', 'slow', 'bunyan']
		]);
		expect(got[0]).toMatchObject({ order: 88231, name: 'shop', user_id: 'u_4932' });
		expect(got[1]!['err']).toMatchObject({ message: 'gateway down' });
	});
});

describe('the frameworks', () => {
	const expectServerError = (
		event: Record<string, any>,
		mechanism: string,
		url: string | undefined
	) => {
		expect(event.exception.values.at(-1)).toMatchObject({
			value: 'gateway down',
			mechanism: { type: mechanism, handled: false }
		});
		expect(event.user).toEqual({ id: 'u_4932' });
		expect(event.tags['flag.new-checkout']).toBe('on');
		expect(event.request).toEqual(url === undefined ? { method: 'GET' } : { method: 'GET', url });
	};

	test("Express: the 500 goes only once, and the app's handler keeps answering", async () => {
		await start();
		const app = express();
		app.get('/order', (_req, _res) =>
			client.withUser('u_4932', async () => {
				client.flag('new-checkout', false);
				throw new Error('gateway down');
			})
		);
		app.get('/forbidden', () => {
			throw Object.assign(new Error('not allowed'), { status: 403 });
		});
		app.get('/handled', () =>
			client.withUser('u_4932', async () => {
				const error = new Error('gateway down');
				client.captureError(error);
				throw error;
			})
		);
		app.use(fitaErrorHandler(client));
		app.use(
			(
				error: Error & { status?: number },
				_req: unknown,
				res: express.Response,
				_next: unknown
			) => {
				res.status(error.status ?? 500).send(`the app answered: ${error.message}`);
			}
		);
		const url = await listen(app);
		const answer = await fetch(`${url}/order?token=must-not-leak`);
		expect(answer.status).toBe(500);
		expect(await answer.text()).toBe('the app answered: gateway down');
		expect((await fetch(`${url}/forbidden`)).status).toBe(403);
		expect((await fetch(`${url}/handled`)).status).toBe(500);
		const got = await errors();
		expect(got).toHaveLength(2);
		expectServerError(errorBy(got, 'express'), 'express', '/order');
		expect(errorBy(got, 'generic').exception.values.at(-1).mechanism.handled).toBe(true);
	});

	test('Express with no handler from the app: Express answers its own 500, as without Fita', async () => {
		await start();
		const app = express();
		app.get('/order', () =>
			client.withUser('u_4932', async () => {
				client.flag('new-checkout', false);
				throw new Error('gateway down');
			})
		);
		app.use(fitaErrorHandler(client));
		const url = await listen(app);
		const answer = await fetch(`${url}/order`);
		expect(answer.status).toBe(500);
		expect(await answer.text()).toContain('<title>Error</title>');
		const got = await errors();
		expect(got).toHaveLength(1);
		expectServerError(got[0]!, 'express', '/order');
	});

	test("Fastify: the 500 goes only once, and the app's error handler still applies", async () => {
		await start();
		const app = Fastify();
		await app.register(fitaFastify(client));
		app.setErrorHandler((error: Error & { statusCode?: number }, _request, reply) => {
			void reply.status(error.statusCode ?? 500).send({ from: 'app', error: error.message });
		});
		app.get('/order', () =>
			client.withUser('u_4932', async () => {
				client.flag('new-checkout', false);
				throw new Error('gateway down');
			})
		);
		app.get('/forbidden', async () => {
			throw Object.assign(new Error('not allowed'), { statusCode: 403 });
		});
		app.register(async (child) => {
			child.get('/inside', () =>
				client.withUser('u_4932', async () => {
					throw new Error('gateway down');
				})
			);
		});
		const answer = await app.inject({ method: 'GET', url: '/order?token=must-not-leak' });
		expect(answer.statusCode).toBe(500);
		expect(answer.json()).toEqual({ from: 'app', error: 'gateway down' });
		expect((await app.inject({ method: 'GET', url: '/forbidden' })).statusCode).toBe(403);
		expect((await app.inject({ method: 'GET', url: '/missing' })).statusCode).toBe(404);
		expect((await app.inject({ method: 'GET', url: '/inside' })).statusCode).toBe(500);
		await app.close();
		const got = await errors();
		expect(got).toHaveLength(2);
		// both have the same mechanism: here it is the address that tells which is which
		got.sort((a, b) => b.request.url.localeCompare(a.request.url));
		expectServerError(got[0]!, 'fastify', '/order');
		expect(got[1]!.request.url).toBe('/inside');
	});

	test('Koa: the 500 goes only once, and Koa answers as it would', async () => {
		await start();
		const app = new Koa();
		app.silent = true;
		app.use(fitaKoa(client));
		app.use(async (ctx) => {
			if (ctx.path === '/forbidden') ctx.throw(403, 'not allowed');
			await client.withUser('u_4932', async () => {
				client.flag('new-checkout', false);
				throw new Error('gateway down');
			});
		});
		const url = await listen(app.callback());
		const answer = await fetch(`${url}/order?token=must-not-leak`);
		expect(answer.status).toBe(500);
		expect(await answer.text()).toBe('Internal Server Error');
		expect((await fetch(`${url}/forbidden`)).status).toBe(403);
		const got = await errors();
		expect(got).toHaveLength(1);
		// without a router there is no route, and the address doesn't go (`/reset/<token>`)
		expectServerError(got[0]!, 'koa', undefined);
	});

	test("Hono: the 500 goes only once, and the app's onError keeps answering", async () => {
		await start();
		const app = new Hono();
		app.use(fitaHono(client, { routePath }));
		app.get('/order', () =>
			client.withUser('u_4932', async () => {
				client.flag('new-checkout', false);
				throw new Error('gateway down');
			})
		);
		app.get('/forbidden', () => {
			throw new HTTPException(403, { message: 'not allowed' });
		});
		app.onError((error, c) =>
			error instanceof HTTPException
				? error.getResponse()
				: c.text(`the app answered: ${error.message}`, 500)
		);
		const answer = await app.request('/order?token=must-not-leak');
		expect(answer.status).toBe(500);
		expect(await answer.text()).toBe('the app answered: gateway down');
		expect((await app.request('/forbidden')).status).toBe(403);
		const got = await errors();
		expect(got).toHaveLength(1);
		expectServerError(got[0]!, 'hono', '/order');
	});

	test('Nest: the 500 goes only once, and Nest answers and writes its own log', async () => {
		await start(fita);
		class Orders {
			order() {
				return client.withUser('u_4932', async () => {
					client.flag('new-checkout', false);
					throw new Error('gateway down');
				});
			}
			forbidden() {
				throw new HttpException('not allowed', 403);
			}
		}
		// Nest's decorators, without the decorator syntax
		for (const [name, path] of [
			['order', 'order'],
			['forbidden', 'forbidden']
		] as const) {
			const descriptor = Object.getOwnPropertyDescriptor(Orders.prototype, name)!;
			Get(path)(Orders.prototype, name, descriptor);
		}
		Controller()(Orders);
		class App {}
		Module({ controllers: [Orders] })(App);

		const logged: unknown[] = [];
		const app = await NestFactory.create(App, {
			logger: {
				log() {},
				warn() {},
				error: (...args: unknown[]) => logged.push(args),
				debug() {},
				verbose() {},
				fatal() {}
			}
		});
		const { HttpAdapterHost } = await import('@nestjs/core');
		app.useGlobalFilters(new FitaExceptionFilter(app.get(HttpAdapterHost).httpAdapter));
		await app.listen(0, '127.0.0.1');
		const url = await app.getUrl();
		const answer = await fetch(`${url.replace('[::1]', '127.0.0.1')}/order?token=must-not-leak`);
		expect(answer.status).toBe(500);
		expect(await answer.json()).toEqual({ statusCode: 500, message: 'Internal server error' });
		const forbidden = await fetch(`${url.replace('[::1]', '127.0.0.1')}/forbidden`);
		expect(forbidden.status).toBe(403);
		await app.close();
		expect(logged).toHaveLength(1);
		const got = await errors();
		expect(got).toHaveLength(1);
		expectServerError(got[0]!, 'nestjs', '/order');
	});

	test('Next: onRequestError sends the error with the path without the query and the route type', async () => {
		await start();
		const onRequestError = fitaOnRequestError(client);
		const error = new Error('gateway down');
		const request = {
			path: '/order?token=must-not-leak',
			method: 'GET',
			headers: { cookie: 'session=must-not-leak' }
		};
		const context = { routerKind: 'App Router', routePath: '/order', routeType: 'route' };
		client.withUser('u_4932', () => {
			client.flag('new-checkout', false);
			onRequestError(error, request, context);
		});
		onRequestError(error, request, context);
		const got = await errors();
		expect(got).toHaveLength(1);
		expectServerError(got[0]!, 'nextjs', '/order');
		expect(got[0]!.extra).toEqual(context);
		expect(JSON.stringify(got[0])).not.toContain('must-not-leak');
	});

	// the route, never the address: a segment can carry a token or an email (`/reset/<token>`, `/u/<email>`)
	describe('the route, not the filled-in path', () => {
		const urlOf = async () => (await errors()).map((e) => e['request']?.url as string | undefined);
		const boom = () => {
			throw new Error('gateway down');
		};

		test('Express: the template, with where the router is mounted', async () => {
			await start();
			const app = express();
			const router = express.Router();
			router.get('/orders/:id', boom);
			app.use('/u/:email', router);
			app.use(fitaErrorHandler(client));
			app.use(
				(_e: unknown, _q: unknown, res: { status(n: number): { end(): void } }, _n: unknown) =>
					res.status(500).end()
			);
			const url = await listen(app);
			await fetch(`${url}/u/ana@example.com/orders/7`).then((r) => r.text());
			expect(await urlOf()).toEqual(['/u/:email/orders/:id']);
		});

		test('Fastify: the route', async () => {
			await start();
			const app = Fastify();
			await app.register(fitaFastify(client));
			app.get('/orders/:id', async () => boom());
			await app.inject({ method: 'GET', url: '/orders/7' });
			await app.close();
			expect(await urlOf()).toEqual(['/orders/:id']);
		});

		test("Koa: @koa/router's route, and without a router, no address at all", async () => {
			await start();
			const app = new Koa();
			app.silent = true;
			app.use(fitaKoa(client));
			app.use(async (ctx, next) => {
				// what @koa/router notes on the context
				if (ctx.path.startsWith('/orders/'))
					(ctx as { _matchedRoute?: string })._matchedRoute = '/orders/:id';
				await next();
			});
			app.use(boom);
			const url = await listen(app.callback());
			await fetch(`${url}/orders/7`).then((r) => r.text());
			await fetch(`${url}/reset/secret-token`).then((r) => r.text());
			expect(await urlOf()).toEqual(['/orders/:id', undefined]);
			expect(JSON.stringify(await errors())).not.toContain('secret-token');
		});

		test('Hono: the route', async () => {
			await start();
			const app = new Hono();
			app.use(fitaHono(client, { routePath }));
			app.get('/orders/:id', boom);
			app.onError((_e, c) => c.text('sorry', 500));
			await app.request('/orders/7');
			expect(await urlOf()).toEqual(['/orders/:id']);
		});

		test("Next: the route's path", async () => {
			await start();
			fitaOnRequestError(client)(
				new Error('gateway down'),
				{ path: '/orders/7?token=x', method: 'GET' },
				{ routerKind: 'App Router', routePath: '/orders/[id]', routeType: 'route' }
			);
			expect(await urlOf()).toEqual(['/orders/[id]']);
		});
	});

	test('nothing in an integration takes the app down, not even with the SDK off', async () => {
		const off = createClient({ console: quiet });
		const handler = fitaErrorHandler(off);
		let passed: unknown;
		handler(new Error('x'), {}, {}, (e) => (passed = e));
		expect(passed).toBeInstanceOf(Error);
		expect(() => fitaPino(off).write('not json\n')).not.toThrow();
		expect(() => fitaBunyan(off).write(null)).not.toThrow();
		expect(() => fitaOnRequestError(off)(null, null as never, null as never)).not.toThrow();
		client = off;
	});
});
