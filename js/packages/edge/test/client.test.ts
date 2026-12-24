// `@fita-sh/edge` against the fake ingestion: the same payloads as `@fita-sh/node` (the logs list, the Sentry envelope,
// the events list), the flags decided from the rules, the request's `waitUntil`, the user per client and per
// `withUser`, the redaction contract, and `withFita` around a worker's handlers. The real worker, on workerd, is in
// e2e/edge.
import { AsyncLocalStorage } from 'node:async_hooks';
import { readFileSync } from 'node:fs';
import { afterEach, beforeEach, describe, expect, test } from 'vitest';

import { fakeIngest, type FakeIngest } from '../../node/test/server.ts';
import { createFita } from '../src/client.ts';
import type { EdgeFita } from '../src/client.ts';
import { withFita } from '../src/index.ts';

const KEY = 'fita_br_sec_test1234567890';

let ingest: FakeIngest;
let client: EdgeFita;
let warnings: string[];

const quiet = (): Console =>
	({
		debug() {},
		log() {},
		info() {},
		error() {},
		warn: (...args: unknown[]) => warnings.push(args.map(String).join(' '))
	}) as unknown as Console;

function start(
	options: Record<string, unknown> = {},
	deps: Parameters<typeof createFita>[0] = {}
): EdgeFita {
	client = createFita({ console: quiet(), ...deps });
	client.init({ key: KEY, host: ingest.url, service: 'worker', release: 'r1', ...options });
	return client;
}

const toggle = (key: string, rules: unknown[]) => ({
	key,
	kind: 'toggle',
	variants: [
		{ key: 'off', value: 'false' },
		{ key: 'on', value: 'true' }
	],
	fallback: 'off',
	on: true,
	rules,
	rest: 'off'
});
const everyone = { who: { kind: 'everyone' }, percent: 100, split: { on: 100 } };

const bodies = (path: string) => ingest.received.filter((r) => r.path === path);
const logs = () =>
	bodies('/v1/logs').flatMap((r) => JSON.parse(r.body) as Record<string, unknown>[]);
const events = () =>
	bodies('/v1/events').flatMap((r) => JSON.parse(r.body) as Record<string, unknown>[]);
const errors = () =>
	bodies('/api/1/envelope/').map((r) => JSON.parse(r.body.split('\n')[2]!) as Record<string, any>);

/** A request's `ctx`, as Workers give it: what `waitUntil` received, to wait for it like the runtime does. */
function executionContext() {
	const kept: Promise<unknown>[] = [];
	return {
		kept,
		ctx: { waitUntil: (p: Promise<unknown>) => void kept.push(p) },
		settle: () => Promise.all(kept)
	};
}

beforeEach(async () => {
	warnings = [];
	ingest = await fakeIngest();
});
afterEach(async () => {
	await client?.close(500);
	await ingest.close();
});

describe('logs, errors and events', () => {
	test('the logs go in a batch, with the key in the header and never in the address', async () => {
		start();
		client.info('order paid', { order: 88231 });
		client.warn('slow');
		client.debug('not in production');
		expect(await client.flush(2000)).toBe(true);
		const [req] = bodies('/v1/logs');
		expect(req!.headers.authorization).toBe(`Bearer ${KEY}`);
		expect(req!.headers['user-agent']).toMatch(/^fita-sh-edge\/\d/);
		expect(ingest.received.every((r) => !r.path.includes(KEY))).toBe(true);
		expect(logs()).toEqual([
			expect.objectContaining({
				level: 'info',
				message: 'order paid',
				order: 88231,
				service: 'worker',
				env: 'production',
				release: 'r1'
			}),
			expect.objectContaining({ level: 'warn', message: 'slow' })
		]);
	});

	test('the error goes in the Sentry envelope, with the chain, the request without the query and the user', async () => {
		start();
		const cause = new Error('database timeout');
		const error = new Error('gateway down', { cause });
		const id = client.forUser('u_4932', { email: 'ana@example.com' }).captureError(
			error,
			{ order: 88231 },
			{
				method: 'POST',
				path: '/checkout?token=must-not-leak'
			}
		);
		expect(id).toMatch(/^[0-9a-f]{32}$/);
		// the same error goes once
		expect(client.captureError(error)).toBe(id);
		await client.flush(2000);
		const [req] = bodies('/api/1/envelope/');
		expect(req!.headers['x-sentry-auth']).toContain(`sentry_key=${KEY}`);
		const event = errors()[0]!;
		expect(event).toMatchObject({
			event_id: id,
			platform: 'javascript',
			release: 'r1',
			request: { method: 'POST', url: '/checkout' },
			user: { id: 'u_4932', email: 'ana@example.com' },
			extra: { order: 88231 },
			contexts: { runtime: { name: expect.any(String) } }
		});
		expect(event.exception.values.map((v: any) => v.value)).toEqual([
			'database timeout',
			'gateway down'
		]);
		expect(event.exception.values.at(-1).mechanism).toEqual({ type: 'generic', handled: true });
		expect(JSON.stringify(event)).not.toContain('must-not-leak');
		expect(errors()).toHaveLength(1);
	});

	test('identify and track, as the user of the client', async () => {
		start();
		const ana = client.forUser('u_4932');
		ana.identify('u_4932', { email: 'ana@example.com', company: 'Shop X' });
		ana.track('purchased', { revenue: 129.9 });
		client.track('anonymous');
		await client.flush(2000);
		expect(events()).toEqual([
			expect.objectContaining({
				type: 'identify',
				person_id: 'u_4932',
				traits: { email: 'ana@example.com', company: 'Shop X' }
			}),
			expect.objectContaining({
				type: 'event',
				name: 'purchased',
				person_id: 'u_4932',
				properties: { revenue: 129.9 }
			}),
			expect.objectContaining({
				type: 'event',
				name: 'anonymous',
				visitor_id: 'server',
				session_id: 'server'
			})
		]);
	});
});

describe('the request', () => {
	test('withExecutionContext hands the sends to waitUntil: they reach Fita with no flush', async () => {
		start();
		const { ctx, kept, settle } = executionContext();
		const request = client.withExecutionContext(ctx);
		request.info('one');
		request.info('two');
		request.captureError(new Error('x'));
		await Promise.resolve();
		// one waitUntil for the turn, and not one per call
		expect(kept).toHaveLength(1);
		await settle();
		expect(logs().map((l) => l['message'])).toEqual(['one', 'two']);
		expect(errors()).toHaveLength(1);
	});

	test('withUser through AsyncLocalStorage, across awaits; without it, only the synchronous part', async () => {
		start({}, { asyncLocalStorage: new AsyncLocalStorage() });
		await client.withUser('u_1', async () => {
			await new Promise((r) => setTimeout(r, 5));
			client.info('after an await');
		});
		await client.close(500);
		ingest.received.length = 0;
		start();
		const sync = client.withUser('u_2', () => {
			client.info('synchronous');
			return 7;
		});
		expect(sync).toBe(7);
		client.info('outside');
		await client.flush(2000);
		expect(logs().map((l) => [l['message'], l['user_id']])).toEqual([
			['synchronous', 'u_2'],
			['outside', undefined]
		]);
	});
});

describe('flags', () => {
	test('decided from the rules, like on Node: the fallback before them, the variant after, one exposure', async () => {
		ingest.rules = [toggle('new-checkout', [everyone])];
		start();
		const ana = client.forUser('u_4932');
		expect(ana.flag('new-checkout', false)).toBe(false);
		expect(await client.ready(2000)).toBe(true);
		expect(ana.flag('new-checkout', false)).toBe(true);
		expect(ana.flag('new-checkout', false)).toBe(true);
		expect(ana.variant('new-checkout', 'x')).toBe('on');
		expect(client.flag('missing', true)).toBe(true);
		await client.flush(2000);
		const asked = bodies('/v1/flags/rules');
		expect(asked.length).toBeGreaterThanOrEqual(1);
		expect(asked[0]!.headers.authorization).toBe(`Bearer ${KEY}`);
		expect(events().filter((e) => e['type'] === 'exposure')).toEqual([
			expect.objectContaining({ flag: 'new-checkout', variant: 'on', person_id: 'u_4932' })
		]);
	});

	test('after the interval, the next flag asks again with the ETag, and the rules in memory keep answering', async () => {
		ingest.rules = [toggle('new-checkout', [everyone])];
		start({ flagsIntervalMs: 1 });
		await client.ready(2000);
		await new Promise((r) => setTimeout(r, 10));
		expect(client.forUser('u').flag('new-checkout', false)).toBe(true);
		await client.flush(2000);
		const asked = bodies('/v1/flags/rules');
		expect(asked.length).toBeGreaterThanOrEqual(2);
		expect(asked.at(-1)!.headers['if-none-match']).toBe('"v1"');
	});

	test("no request asks for redirect: 'error', which Workers refuse without a compatibility flag", async () => {
		ingest.rules = [toggle('new-checkout', [everyone])];
		const asked: string[] = [];
		// workerd's fetch, as it answers without `fetch_redirect_error`
		const workersFetch = (input: RequestInfo | URL, init?: RequestInit) => {
			asked.push(String(init?.redirect));
			if (init?.redirect === 'error')
				return Promise.reject(new TypeError('Invalid redirect value. Use "follow" or "manual".'));
			return fetch(input, init);
		};
		start({}, { fetch: workersFetch });
		expect(await client.ready(2000)).toBe(true);
		client.forUser('u_1').info('x');
		await client.flush(2000);
		expect(asked.length).toBeGreaterThanOrEqual(2);
		expect(asked.every((r) => r === 'manual')).toBe(true);
	});

	test("the variant a user got goes on that user's logs and errors, as on Node (`flag.<name>`)", async () => {
		ingest.rules = [toggle('new-checkout', [everyone])];
		start();
		await client.ready(2000);
		const ana = client.forUser('u_4932');
		ana.flag('new-checkout', false);
		ana.info('charging order');
		ana.captureError(new Error('gateway down'));
		client.info('without a user');
		await client.flush(2000);
		expect(logs().map((l) => [l['message'], l['flag.new-checkout']])).toEqual([
			['charging order', 'on'],
			['without a user', undefined]
		]);
		expect(errors()[0]!.tags).toMatchObject({ 'flag.new-checkout': 'on' });
	});

	test('the cohort rule: only the API answers it, valid for 60 s; until then the flag decides without it', async () => {
		const vip = { who: { kind: 'cohort', value: 'vip' }, percent: 100, split: { off: 100 } };
		ingest.rules = [toggle('new-checkout', [vip, everyone])];
		const cohortFetch = (input: RequestInfo | URL, init?: RequestInit) =>
			(input instanceof Request ? input.url : input.toString()).endsWith('/v1/flags') &&
			init?.method === 'POST'
				? Promise.resolve(
						Response.json({ flags: { 'new-checkout': { variant: 'off', value: 'false' } } })
					)
				: fetch(input, init);
		start({}, { fetch: cohortFetch });
		await client.ready(2000);
		const ana = client.forUser('u_vip', { email: 'vip@example.com' });
		expect(ana.flag('new-checkout', false)).toBe(true);
		await client.flush(2000);
		expect(ana.flag('new-checkout', false)).toBe(false);
	});

	test('rules in a newer schema are not used: the fallback answers, one warning, and the next ask has no ETag', async () => {
		ingest.rules = [toggle('new-checkout', [everyone])];
		ingest.schema = 2;
		start({ flagsIntervalMs: 1 });
		expect(await client.ready(300)).toBe(false);
		await new Promise((r) => setTimeout(r, 10));
		expect(client.forUser('u').flag('new-checkout', false)).toBe(false);
		await client.flush(2000);
		const asked = bodies('/v1/flags/rules');
		expect(asked.length).toBeGreaterThanOrEqual(2);
		expect(asked.every((r) => r.headers['if-none-match'] === undefined)).toBe(true);
		expect(warnings.filter((w) => w.includes('schema'))).toHaveLength(1);
	});

	test('rejected rules (401) warn once and the flags answer the fallback; a failure backs off', async () => {
		ingest.status['/v1/flags/rules'] = 401;
		start();
		expect(await client.ready(500)).toBe(false);
		expect(client.flag('new-checkout', true)).toBe(true);
		expect(warnings.join()).toContain('flags');
		await client.close(100);
		ingest.status['/v1/flags/rules'] = 500;
		start();
		expect(await client.ready(500)).toBe(false);
		const asked = bodies('/v1/flags/rules').length;
		client.flag('new-checkout', false);
		expect(bodies('/v1/flags/rules').length).toBe(asked);
	});

	test('the key, host and service from process.env, where the runtime has it (Vercel Edge)', async () => {
		const before = { ...process.env };
		Object.assign(process.env, {
			FITA_KEY: KEY,
			FITA_HOST: ingest.url,
			FITA_SERVICE: 'from-env',
			FITA_RELEASE: 'r9'
		});
		try {
			client = createFita({ console: quiet() });
			client.init();
			client.info('x');
			await client.flush(2000);
			expect(logs()[0]).toMatchObject({ service: 'from-env', release: 'r9' });
		} finally {
			for (const k of ['FITA_KEY', 'FITA_HOST', 'FITA_SERVICE', 'FITA_RELEASE'])
				delete process.env[k];
			Object.assign(process.env, before);
		}
	});

	test('the rule fetch of a request is handed to its waitUntil', async () => {
		ingest.rules = [toggle('new-checkout', [everyone])];
		start();
		const { ctx, kept, settle } = executionContext();
		client.withExecutionContext(ctx).flag('new-checkout', false);
		expect(kept.length).toBeGreaterThanOrEqual(1);
		await settle();
		expect(client.forUser('u').flag('new-checkout', false)).toBe(true);
	});
});

describe('withFita', () => {
	test('starts from env on the first request, sends after the response, and the escaped error goes as unhandled and is thrown again', async () => {
		const own = createFita({ console: quiet() });
		client = own;
		let inits = 0;
		const worker = withFita(
			(env: { FITA_KEY: string; HOST: string }) => {
				inits++;
				return { key: env.FITA_KEY, host: env.HOST, service: 'worker' };
			},
			{
				async fetch(request: Request, _env: unknown, _ctx: unknown) {
					own.info('handled', { path: new URL(request.url).pathname });
					if (new URL(request.url).pathname === '/boom') throw new Error('the handler broke');
					return new Response('ok');
				}
			},
			own
		);
		const env = { FITA_KEY: KEY, HOST: ingest.url };
		const first = executionContext();
		const response = await worker.fetch(new Request('https://w.example/ok'), env, first.ctx);
		expect(response.status).toBe(200);
		await first.settle();
		const second = executionContext();
		await expect(
			worker.fetch(
				new Request('https://w.example/boom?token=x', { method: 'POST' }),
				env,
				second.ctx
			)
		).rejects.toThrow('the handler broke');
		await second.settle();
		expect(inits).toBe(1);
		expect(logs().map((l) => l['path'])).toEqual(['/ok', '/boom']);
		const event = errors()[0]!;
		// the filled-in path can carry a token or an e-mail (/reset/<token>): without the app's route, it doesn't go
		expect(event.request).toEqual({ method: 'POST' });
		expect(JSON.stringify(event)).not.toContain('/boom');
		expect(event.exception.values.at(-1).mechanism).toEqual({ type: 'cloudflare', handled: false });
	});

	test('scheduled and queue handlers too; other properties stay', async () => {
		const own = createFita({ console: quiet() });
		client = own;
		const worker = withFita(
			{ key: KEY, host: ingest.url },
			{
				async scheduled(_controller: unknown, _env: unknown, _ctx: unknown) {
					throw new Error('cron broke');
				},
				name: 'kept'
			},
			own
		);
		const { ctx, settle } = executionContext();
		await expect(worker.scheduled({}, {}, ctx)).rejects.toThrow('cron broke');
		await settle();
		expect(worker.name).toBe('kept');
		expect(errors()[0]!.exception.values.at(-1).mechanism.type).toBe('cloudflare.scheduled');
	});

	test('an instance of a class keeps the methods of its prototype', async () => {
		const own = createFita({ console: quiet() });
		client = own;
		class Handlers {
			greeting = 'ok';
			async fetch(_request: Request, _env: unknown, _ctx: unknown) {
				return new Response(this.greeting);
			}
			email() {
				return 'email handled';
			}
		}
		const worker = withFita({ key: KEY, host: ingest.url }, new Handlers(), own);
		const { ctx, settle } = executionContext();
		const response = await worker.fetch(new Request('https://w.example/'), {}, ctx);
		await settle();
		expect(await response.text()).toBe('ok');
		expect(worker.email()).toBe('email handled');
	});

	test('a class (WorkerEntrypoint) is wrapped too, with env and ctx from the instance', async () => {
		const own = createFita({ console: quiet() });
		client = own;
		class Entrypoint {
			readonly ctx: { waitUntil(p: Promise<unknown>): void };
			readonly env: { FITA_KEY: string; HOST: string };
			constructor(
				ctx: { waitUntil(p: Promise<unknown>): void },
				env: { FITA_KEY: string; HOST: string }
			) {
				this.ctx = ctx;
				this.env = env;
			}
			async fetch(request: Request) {
				if (new URL(request.url).pathname === '/boom') throw new Error('entrypoint broke');
				return new Response('from the class');
			}
		}
		const Wrapped = withFita(
			(env: { FITA_KEY: string; HOST: string }) => ({ key: env.FITA_KEY, host: env.HOST }),
			Entrypoint,
			own
		);
		const { ctx, settle } = executionContext();
		const instance = new Wrapped(ctx, { FITA_KEY: KEY, HOST: ingest.url });
		expect(await (await instance.fetch(new Request('https://w.example/'))).text()).toBe(
			'from the class'
		);
		await expect(instance.fetch(new Request('https://w.example/boom'))).rejects.toThrow(
			'entrypoint broke'
		);
		await settle();
		expect(errors()[0]!.exception.values.at(-1).mechanism).toEqual({
			type: 'cloudflare',
			handled: false
		});
	});
});

describe('what never leaves, and what never breaks', () => {
	test('flush leaves no timer behind (Node, Bun and Deno would stay up for it)', async () => {
		start();
		client.info('one');
		const created = new Map<unknown, number>();
		const cleared = new Set<unknown>();
		const realSet = globalThis.setTimeout;
		const realClear = globalThis.clearTimeout;
		globalThis.setTimeout = ((fn: () => void, ms?: number) => {
			const id = realSet(fn, ms);
			created.set(id, ms ?? 0);
			return id;
		}) as typeof setTimeout;
		globalThis.clearTimeout = (id: Parameters<typeof clearTimeout>[0]) => {
			cleared.add(id);
			realClear(id);
		};
		try {
			await client.flush(5_000);
		} finally {
			globalThis.setTimeout = realSet;
			globalThis.clearTimeout = realClear;
		}
		const left = [...created].filter(([id, ms]) => ms >= 1_000 && !cleared.has(id));
		expect(left).toEqual([]);
	});

	type Field = {
		name: string;
		options: { fields?: (string | { regex: string })[]; allow?: string[]; patterns?: boolean };
		input: unknown;
		expected: Record<string, unknown>;
	};
	const redact = JSON.parse(
		readFileSync(new URL('../../../../contract/redact.json', import.meta.url), 'utf8')
	) as { fields: Field[]; v2: { replaces: string[]; fields: Field[] } };
	const fieldCases = [
		...redact.fields.filter((c) => !redact.v2.replaces.includes(c.name)),
		...redact.v2.fields
	];

	test('contract/redact.json (fields), each case with its options, through the whole client', async () => {
		let checked = 0;
		for (const { name, options, input, expected } of fieldCases) {
			if (!input || typeof input !== 'object' || Array.isArray(input)) continue;
			ingest.received.length = 0;
			start({
				redact: {
					...options,
					fields: (options.fields ?? []).map((f) =>
						typeof f === 'string' ? f : new RegExp(f.regex)
					)
				}
			});
			client.info('m', input as Record<string, unknown>);
			await client.flush(1000);
			const [log] = logs();
			for (const k of Object.keys(expected))
				expect([name, k, log![k]]).toEqual([name, k, expected[k]]);
			await client.close(10);
			checked++;
		}
		expect(checked).toBeGreaterThan(5);
	});

	test('without a key, with the public key, or with an HTTP host outside the machine: off or warned, never thrown', () => {
		for (const options of [{ key: undefined }, { key: 'wrong' }, { host: 'http://evil.example' }]) {
			client = createFita({ console: quiet() });
			expect(() => client.init({ key: KEY, host: ingest.url, ...options })).not.toThrow();
			expect(() => client.info('x')).not.toThrow();
		}
		start({ key: 'fita_br_pub_test1234567890' });
		expect(warnings.join()).toContain('secret key');
	});

	test('a getter that throws, a beforeSend that throws and a ctx without waitUntil take nothing down', async () => {
		start({
			beforeSend: () => {
				throw new Error('the app broke');
			}
		});
		const bad = Object.defineProperty({}, 'x', {
			enumerable: true,
			get() {
				throw new Error('nope');
			}
		});
		expect(() => client.info('bad', bad)).not.toThrow();
		expect(() => client.withExecutionContext({} as never).info('no ctx')).not.toThrow();
		await client.flush(2000);
		expect(logs().map((l) => l['message'])).toEqual(['bad', 'no ctx']);
	});

	test('the burst cap, as in contract/burst.json', async () => {
		start({ burst: { max: 3, periodMs: 60_000 } });
		for (let i = 0; i < 10; i++) client.info(`line ${i}`);
		await client.flush(2000);
		expect(logs().filter((l) => String(l['message']).startsWith('line'))).toHaveLength(3);
		expect(logs().find((l) => l['fita.dropped'])?.['fita.dropped']).toBe(7);
	});

	test('in development, nothing goes out', async () => {
		start({ env: 'development' });
		client.info('local');
		await client.flush(500);
		expect(bodies('/v1/logs')).toEqual([]);
	});
});

describe('the package', () => {
	test('the built file imports nothing: no Node API, no dependency', () => {
		const built = readFileSync(new URL('../dist/index.js', import.meta.url), 'utf8');
		expect(built).not.toMatch(/from ['"]node:/);
		expect(built).not.toMatch(/^import .* from ['"][^.]/m);
		expect(built).not.toMatch(/require\(/);
	});
});
