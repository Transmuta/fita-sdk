// The request's context: the fields that go with every log and error inside `withFields` (Sentry's tags and
// context), and the breadcrumbs (contract/breadcrumbs.json), kept per request and never per process.
import { readFileSync } from 'node:fs';
import {
	createServer,
	request as httpRequest,
	type IncomingMessage,
	type Server,
	type ServerResponse
} from 'node:http';
import type { AddressInfo } from 'node:net';
import { afterEach, beforeEach, describe, expect, test } from 'vitest';

import { cleanUrl } from '../../shared/src/trail.ts';
import { createClient } from '../src/client.ts';
import { setRoute } from '../src/requests.ts';
import type { Fita, Options } from '../src/types.ts';
import { fakeIngest, type FakeIngest } from './server.ts';

const KEY = 'fita_br_sec_test1234567890';

type Contract = {
	max: number;
	message_max: number;
	levels: Record<string, string>;
	urls: { name: string; input: string; expected: string; full: string }[];
};
const CONTRACT = JSON.parse(
	readFileSync(new URL('../../../../contract/breadcrumbs.json', import.meta.url), 'utf8')
) as Contract;

let ingest: FakeIngest;
let client: Fita;
let servers: Server[];

const quiet = () =>
	({ debug() {}, log() {}, info() {}, warn() {}, error() {} }) as unknown as Console;

function start(o: Options = {}): Fita {
	client = createClient({ console: quiet() });
	client.init({
		key: KEY,
		host: ingest.url,
		console: false,
		flushOnExit: false,
		captureUncaught: false,
		metrics: false,
		service: 'checkout',
		...o
	});
	return client;
}

async function errors(count = 1): Promise<Record<string, any>[]> {
	await client.flush(2000);
	const received = await ingest.waitFor('/api/1/envelope/', count);
	return received.map((r) => JSON.parse(r.body.split('\n')[2]!) as Record<string, any>);
}

async function logs(): Promise<Record<string, any>[]> {
	await client.flush(2000);
	const received = await ingest.waitFor('/v1/logs');
	return received.flatMap((r) => JSON.parse(r.body) as Record<string, any>[]);
}

const crumbsOf = (event: Record<string, any>) =>
	(event['breadcrumbs']?.values ?? []) as Record<string, any>[];

async function listen(
	handler: (req: IncomingMessage, res: ServerResponse) => void
): Promise<string> {
	const server = createServer(handler);
	servers.push(server);
	await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
	return `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
}

const tick = () => new Promise((resolve) => setTimeout(resolve, 5));

beforeEach(async () => {
	for (const name of Object.keys(process.env))
		if (name.startsWith('FITA_')) delete process.env[name];
	servers = [];
	ingest = await fakeIngest();
});

afterEach(async () => {
	await client?.close(500);
	await ingest.close();
	for (const server of servers) await new Promise((resolve) => server.close(resolve));
});

describe('withFields', () => {
	test('the fields go with every log and error inside, and not outside', async () => {
		start();
		await client.withFields({ tenant: 'acme', plan: 'pro' }, async () => {
			client.info('charging', { order: 7 });
			await tick();
			client.captureError(new Error('card declined'), { attempt: 2 });
		});
		client.info('outside');
		const sent = await logs();
		expect(sent.find((l) => l['message'] === 'charging')).toMatchObject({
			tenant: 'acme',
			plan: 'pro',
			order: 7
		});
		expect(sent.find((l) => l['message'] === 'outside')).not.toHaveProperty('tenant');
		const [event] = await errors();
		expect(event!['extra']).toMatchObject({ tenant: 'acme', plan: 'pro', attempt: 2 });
	});

	test("nested fields add up, the inner ones win, and the log's own fields win over all", async () => {
		start();
		client.withFields({ tenant: 'acme', region: 'sp' }, () =>
			client.withFields({ region: 'rj' }, () => client.info('step', { tenant: 'own' }))
		);
		const [log] = await logs();
		expect(log).toMatchObject({ tenant: 'own', region: 'rj' });
	});

	test('withUser inside keeps the fields, and withFields inside keeps the user', async () => {
		start();
		client.withFields({ tenant: 'acme' }, () =>
			client.withUser('u_1', () => client.withFields({ step: 'pay' }, () => client.info('in')))
		);
		const [log] = await logs();
		expect(log).toMatchObject({ tenant: 'acme', step: 'pay', user_id: 'u_1' });
	});

	test("an error that leaves withFields carries them to the framework's handler, outside", async () => {
		start();
		let caught: unknown;
		try {
			client.withFields({ tenant: 'acme' }, () => {
				client.info('before the error');
				throw new Error('boom');
			});
		} catch (error) {
			caught = error;
		}
		client.captureError(caught);
		const [event] = await errors();
		expect(event!['extra']).toMatchObject({ tenant: 'acme' });
		expect(crumbsOf(event!).map((c) => c['message'])).toEqual(['before the error']);
	});

	test('the passwords in the fields go through redaction', async () => {
		start();
		client.withFields({ password: 'must-not-leak' }, () => client.info('x'));
		const [log] = await logs();
		expect(JSON.stringify(log)).not.toContain('must-not-leak');
	});

	test('without a function, or with fields that are not an object, it just runs', () => {
		start();
		expect(client.withFields({ a: 1 }, undefined as never)).toBeUndefined();
		expect(client.withFields(null as never, () => 3)).toBe(3);
		expect(client.withFields('x' as never, () => 4)).toBe(4);
	});
});

describe('breadcrumbs (contract/breadcrumbs.json)', () => {
	test.each(CONTRACT.urls)('the URL: $name', ({ input, expected, full }) => {
		expect(cleanUrl(input)).toBe(expected);
		expect(cleanUrl(input, { fullPaths: true })).toBe(full);
	});

	test("the request's logs go with its error, oldest first, with Sentry's level and no fields", async () => {
		start({ logLevel: 'debug' });
		client.withFields({}, () => {
			for (const level of ['debug', 'info', 'warn', 'error'] as const)
				client[level](`a ${level} step`, { secret_field: 'no' });
			client.captureError(new Error('then it broke'));
		});
		const [event] = await errors();
		const crumbs = crumbsOf(event!);
		expect(crumbs.map((c) => [c['category'], c['level'], c['message']])).toEqual(
			Object.entries(CONTRACT.levels).map(([level, sentry]) => ['log', sentry, `a ${level} step`])
		);
		expect(JSON.stringify(crumbs)).not.toContain('secret_field');
		expect(typeof crumbs[0]!['timestamp']).toBe('number');
	});

	test(`only the last ${CONTRACT.max}, each message cut at ${CONTRACT.message_max}`, async () => {
		start();
		client.withFields({}, () => {
			for (let i = 0; i < CONTRACT.max + 10; i++) client.info(`step ${i} ${'x'.repeat(400)}`);
			client.captureError(new Error('then it broke'));
		});
		const [event] = await errors();
		const crumbs = crumbsOf(event!);
		expect(crumbs).toHaveLength(CONTRACT.max);
		expect(crumbs[0]!['message']).toMatch(/^step 10 /);
		expect(String(crumbs[0]!['message']).length).toBeLessThanOrEqual(CONTRACT.message_max);
	});

	test('two requests at the same time keep their own trails', async () => {
		start();
		const run = (who: string) =>
			client.withFields({ who }, async () => {
				for (let i = 0; i < 3; i++) {
					client.info(`${who} step ${i}`);
					await tick();
				}
				client.captureError(new Error(`${who} broke`));
			});
		await Promise.all([run('ana'), run('bia')]);
		const sent = await errors(2);
		for (const event of sent) {
			const who = String(event['exception'].values.at(-1).value).split(' ')[0];
			expect(crumbsOf(event).map((c) => c['message'])).toEqual([
				`${who} step 0`,
				`${who} step 1`,
				`${who} step 2`
			]);
		}
	});

	test('outside a request nothing is kept: the error goes without breadcrumbs', async () => {
		start();
		client.info('a step outside');
		client.captureError(new Error('loose'));
		const [event] = await errors();
		expect(event!).not.toHaveProperty('breadcrumbs');
	});

	test('each request the HTTP server receives is a context of its own', async () => {
		start();
		const url = await listen((req, res) => {
			const who = req.url!.slice(1);
			client.info(`${who} arrived`);
			setTimeout(() => {
				client.info(`${who} worked`);
				client.captureError(new Error(`${who} broke`));
				res.end('ok');
			}, 10);
		});
		await Promise.all(['ana', 'bia'].map((who) => fetch(`${url}/${who}`).then((r) => r.text())));
		const sent = await errors(2);
		for (const event of sent) {
			const who = String(event['exception'].values.at(-1).value).split(' ')[0];
			expect(crumbsOf(event).map((c) => c['message'])).toEqual([`${who} arrived`, `${who} worked`]);
		}
	});

	test("an event tracked in a request goes with the request's route as its page, never the address", async () => {
		start();
		const url = await listen((req, res) => {
			// what a framework integration does (SvelteKit's handle, Nuxt's plugin), or Next and Express by themselves
			if (req.url!.startsWith('/orders/')) setRoute(req, '/orders/[id]');
			client.track('viewed');
			res.end('ok');
		});
		for (const path of ['/orders/88231', '/no-route']) await (await fetch(url + path)).text();
		client.track('outside');
		await client.flush(2000);
		const events = (await ingest.waitFor('/v1/events')).flatMap(
			(r) => JSON.parse(r.body) as Record<string, any>[]
		);
		expect(events.map((e) => [e['name'], e['path']])).toEqual([
			['viewed', '/orders/[id]'],
			['viewed', undefined],
			['outside', undefined]
		]);
	});

	test('the outgoing requests go as steps, with the method, the clean URL and the status', async () => {
		start();
		const other = await listen((_req, res) => {
			res.statusCode = 404;
			res.end('no');
		});
		await client.withFields({}, async () => {
			await fetch(`${other}/orders/7?token=abc`, { method: 'POST', body: 'x' }).then((r) =>
				r.text()
			);
			await new Promise<void>((resolve) =>
				httpRequest(`${other}/stock?sku=1`, (res) => {
					res.resume();
					res.on('end', resolve);
				}).end()
			);
			client.captureError(new Error('then it broke'));
		});
		const [event] = await errors();
		const http = crumbsOf(event!).filter((c) => c['category'] === 'http');
		expect(http.map((c) => c['data'])).toEqual([
			{ method: 'POST', url: `${other}/orders/7`, status_code: 404 },
			{ method: 'GET', url: `${other}/stock`, status_code: 404 }
		]);
		expect(JSON.stringify(event)).not.toContain('token=abc');
		// the SDK's own requests to Fita are not steps
		expect(JSON.stringify(http)).not.toContain(ingest.url);
	});

	test('a secret in the path of an outgoing request does not go with the error', async () => {
		start();
		const other = await listen((_req, res) => res.end('ok'));
		await client.withFields({}, async () => {
			await fetch(`${other}/files/a8F3kz9QpL2mX7vB4nR1/report.pdf`).then((r) => r.text());
			client.captureError(new Error('then it broke'));
		});
		const [event] = await errors();
		const http = crumbsOf(event!).filter((c) => c['category'] === 'http');
		expect(http.map((c) => c['data']['url'])).toEqual([`${other}/files/[redacted]/report.pdf`]);
		expect(JSON.stringify(event)).not.toContain('a8F3kz9QpL2mX7vB4nR1');
	});

	test('breadcrumbs: { fullPaths: true } keeps the whole path, still without the query', async () => {
		start({ breadcrumbs: { fullPaths: true } });
		const other = await listen((_req, res) => res.end('ok'));
		await client.withFields({}, async () => {
			await fetch(`${other}/files/a8F3kz9QpL2mX7vB4nR1/report.pdf?sig=abc`).then((r) => r.text());
			client.captureError(new Error('then it broke'));
		});
		const [event] = await errors();
		const http = crumbsOf(event!).filter((c) => c['category'] === 'http');
		expect(http.map((c) => c['data']['url'])).toEqual([
			`${other}/files/a8F3kz9QpL2mX7vB4nR1/report.pdf`
		]);
	});

	test('breadcrumbs: false turns them off', async () => {
		start({ breadcrumbs: false });
		client.withFields({}, () => {
			client.info('a step');
			client.captureError(new Error('then it broke'));
		});
		const [event] = await errors();
		expect(event!).not.toHaveProperty('breadcrumbs');
	});

	test('the secrets in a step go through redaction', async () => {
		start();
		client.withFields({}, () => {
			client.info('calling https://api.example.com/x?token=must-not-leak');
			client.captureError(new Error('then it broke'));
		});
		const [event] = await errors();
		expect(JSON.stringify(event)).not.toContain('must-not-leak');
	});
});
