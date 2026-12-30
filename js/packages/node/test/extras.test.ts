// What the Node SDK gained against Sentry and PostHog (docs/node-gaps.md): `ignoreErrors`
// (contract/ignore_errors.json), `fita.span`, `wrapHandler` for function handlers, heartbeats through the Sentry
// check-in, and `getAllFlags` for the browser's bootstrap.
import { readFileSync } from 'node:fs';
import { runInNewContext } from 'node:vm';
import { afterEach, beforeEach, describe, expect, test } from 'vitest';

import { ignoreMatchers, isIgnored } from '../../shared/src/ignore.ts';
import { registry, TRACING, type TracingBridge } from '../../shared/src/tracing-link.ts';
import { createClient } from '../src/client.ts';
import { toHtmlJson } from '../src/html.ts';
import { wrapHandler } from '../src/lambda.ts';
import type { Fita, Options } from '../src/types.ts';
import { fakeIngest, type FakeIngest } from './server.ts';

const KEY = 'fita_br_sec_test1234567890';

type IgnoreCase = {
	name: string;
	patterns: (string | { regex: string })[];
	error: { type: string; message: string };
	ignored: boolean;
};
const IGNORE = JSON.parse(
	readFileSync(new URL('../../../../contract/ignore_errors.json', import.meta.url), 'utf8')
) as { cases: IgnoreCase[] };

let ingest: FakeIngest;
let client: Fita;
let warnings: string[];

const quiet = () =>
	({
		debug() {},
		log() {},
		info() {},
		error() {},
		warn: (...args: unknown[]) => warnings.push(args.map(String).join(' '))
	}) as unknown as Console;

function start(o: Options = {}): Fita {
	client = createClient({ console: quiet() });
	client.init({
		key: KEY,
		host: ingest.url,
		console: false,
		flushOnExit: false,
		captureUncaught: false,
		metrics: false,
		service: 'billing',
		release: 'r9',
		...o
	});
	return client;
}

const envelopes = () =>
	ingest.received
		.filter((r) => r.path === '/api/1/envelope/')
		.map((r) => r.body.split('\n').map((line) => (line ? JSON.parse(line) : line)));

beforeEach(async () => {
	for (const name of Object.keys(process.env))
		if (name.startsWith('FITA_')) delete process.env[name];
	warnings = [];
	ingest = await fakeIngest();
});

afterEach(async () => {
	delete registry[TRACING];
	await client?.close(500);
	await ingest.close();
});

describe('ignoreErrors (contract/ignore_errors.json)', () => {
	test.each(IGNORE.cases)('$name', ({ patterns, error, ignored }) => {
		const matchers = ignoreMatchers(
			patterns.map((p) => (typeof p === 'string' ? p : new RegExp(p.regex))),
			() => {}
		);
		expect(isIgnored(matchers, error.type, error.message)).toBe(ignored);
	});

	test('an ignored error is not sent, from captureError or from a framework', async () => {
		start({ ignoreErrors: ['ECONNRESET', /^Timeout/] });
		expect(client.captureError(new Error('socket hang up ECONNRESET'))).toBeUndefined();
		expect(client.captureError(new Error('Timeout after 3 s'))).toBeUndefined();
		expect(client.captureError(new Error('a real one'))).toEqual(expect.any(String));
		await client.flush(2000);
		const sent = envelopes();
		expect(sent).toHaveLength(1);
		expect(JSON.stringify(sent[0])).toContain('a real one');
	});

	test('a pattern that is neither a text nor an expression is left out, with a warning', () => {
		start({ ignoreErrors: ['ok', 42 as never] });
		expect(warnings.join('\n')).toMatch(/ignoreErrors/);
		expect(client.captureError(new Error('ok then'))).toBeUndefined();
	});
});

describe('fita.span', () => {
	test('without tracing it only runs the function, sync or async, and lets the error through', async () => {
		start();
		expect(client.span('charge', () => 42)).toBe(42);
		await expect(client.span('charge', async () => 'later')).resolves.toBe('later');
		expect(() =>
			client.span('charge', () => {
				throw new Error('declined');
			})
		).toThrow('declined');
	});

	test('with tracing, the function runs inside the span the tracing package opens', () => {
		start();
		const opened: [string, unknown][] = [];
		registry[TRACING] = {
			span: (name: string, fn: () => unknown, attributes?: unknown) => {
				opened.push([name, attributes]);
				return fn();
			}
		} as unknown as TracingBridge;
		expect(client.span('charge', () => 'paid', { 'order.id': 7 })).toBe('paid');
		expect(opened).toEqual([['charge', { 'order.id': 7 }]]);
	});

	test('a tracing package that breaks before running the function still runs it, once', () => {
		start();
		registry[TRACING] = {
			span: () => {
				throw new Error('tracing broke');
			}
		} as unknown as TracingBridge;
		let runs = 0;
		expect(client.span('charge', () => ++runs)).toBe(1);
		expect(runs).toBe(1);
	});

	test('without a function, nothing happens', () => {
		start();
		expect(client.span('charge', undefined as never)).toBeUndefined();
	});
});

describe('wrapHandler (AWS Lambda and other function handlers)', () => {
	test("what the invocation sent is at Fita before the handler's promise resolves", async () => {
		start();
		const handler = wrapHandler(async (event: { order: number }, _context: unknown) => {
			client.info('charging', { order: event.order });
			return { status: 'paid' };
		}, client);
		await expect(handler({ order: 7 }, { awsRequestId: 'req-1' })).resolves.toEqual({
			status: 'paid'
		});
		const logs = ingest.received.filter((r) => r.path === '/v1/logs');
		expect(logs).toHaveLength(1);
		expect(JSON.parse(logs[0]!.body)[0]).toMatchObject({ message: 'charging', order: 7 });
	});

	test('an error that escapes goes as unhandled, is at Fita, and is thrown again', async () => {
		start();
		const handler = wrapHandler(async (_event: unknown, _context: unknown) => {
			client.info('a step');
			throw new Error('charge failed');
		}, client);
		await expect(handler({}, { awsRequestId: 'req-2' })).rejects.toThrow('charge failed');
		const [envelope] = envelopes();
		const event = envelope![2] as Record<string, any>;
		expect(event['exception'].values.at(-1).mechanism).toEqual({
			type: 'aws-lambda',
			handled: false
		});
		// each invocation is a request: its steps go with its error
		expect(event['breadcrumbs'].values.map((c: { message: string }) => c.message)).toEqual([
			'a step'
		]);
	});

	test('a handler that is not a function comes back as it is', () => {
		start();
		expect(wrapHandler(undefined as never, client)).toBeUndefined();
	});
});

const heartbeats = JSON.parse(
	readFileSync(new URL('../../../../contract/heartbeats.json', import.meta.url), 'utf8')
) as {
	cases: {
		name: string;
		slug: string;
		status?: 'ok' | 'error';
		duration_ms?: number;
		expected: Record<string, unknown> | null;
	}[];
};

describe('heartbeats (the Sentry check-in, contract/heartbeats.json)', () => {
	test.each(heartbeats.cases)('the contract: $name', async (c) => {
		start();
		const options = c.duration_ms === undefined ? undefined : { durationMs: c.duration_ms };
		client.heartbeat(c.slug, c.status, options);
		await client.flush(2000);
		const sent = envelopes().map((e) => e[2] as Record<string, unknown>);
		expect(sent).toHaveLength(c.expected ? 1 : 0);
		if (!c.expected) return;
		const { check_in_id, environment, release, ...rest } = sent[0]!;
		expect(rest).toEqual(c.expected);
		expect([environment, release]).toEqual(['production', 'r9']);
		expect(check_in_id).toMatch(/^[0-9a-f]{32}$/);
	});

	test('heartbeat sends an ok check-in with the slug, the environment and the release', async () => {
		start();
		client.heartbeat('backup-nightly');
		await client.flush(2000);
		const [header, item, body] = envelopes()[0] as Record<string, any>[];
		expect(item).toEqual({ type: 'check_in' });
		expect(header!['sdk']).toMatchObject({ name: 'fita-sh.node' });
		expect(body).toMatchObject({
			monitor_slug: 'backup-nightly',
			status: 'ok',
			environment: 'production',
			release: 'r9'
		});
		expect(body!['check_in_id']).toMatch(/^[0-9a-f]{32}$/);
	});

	test('withHeartbeat says ok with the duration, or error, and gives back what the job did', async () => {
		start();
		await expect(client.withHeartbeat('import', async () => 'done')).resolves.toBe('done');
		await expect(
			client.withHeartbeat('import', async () => {
				throw new Error('feed down');
			})
		).rejects.toThrow('feed down');
		expect(client.withHeartbeat('sync', () => 3)).toBe(3);
		await client.flush(2000);
		const bodies = envelopes()
			.filter((e) => (e[1] as { type?: string }).type === 'check_in')
			.map((e) => e[2] as Record<string, any>);
		// they go several at a time, and may arrive out of order
		expect(bodies.map((b) => `${b['monitor_slug']} ${b['status']}`).sort()).toEqual([
			'import error',
			'import ok',
			'sync ok'
		]);
		for (const body of bodies) expect(typeof body['duration']).toBe('number');
	});

	test('a slug that is not text, empty or too long sends nothing, with a warning', async () => {
		start();
		client.heartbeat('');
		client.heartbeat(7 as never);
		client.heartbeat('x'.repeat(200));
		await client.flush(2000);
		expect(envelopes()).toHaveLength(0);
		expect(warnings.join('\n')).toMatch(/heartbeat/);
	});
});

describe('getAllFlags (for the browser bootstrap)', () => {
	const toggle = (key: string, clientSide?: boolean) => ({
		key,
		kind: 'toggle',
		variants: [
			{ key: 'off', value: 'false' },
			{ key: 'on', value: 'true' }
		],
		fallback: 'off',
		on: true,
		rules: [{ who: { kind: 'everyone' }, percent: 100, split: { on: 100 } }],
		rest: 'off',
		...(clientSide === undefined ? {} : { client_side: clientSide })
	});

	test("every flag decided for the request's user, in the shape the browser takes, without exposures", async () => {
		ingest.rules = [toggle('new-checkout'), toggle('dark-mode')];
		start();
		await client.ready(2000);
		const all = client.withUser('u_1', () => client.getAllFlags());
		expect(all).toEqual({
			'new-checkout': { variant: 'on', value: 'true' },
			'dark-mode': { variant: 'on', value: 'true' }
		});
		await client.flush(2000);
		expect(ingest.received.filter((r) => r.path === '/v1/events')).toHaveLength(0);
	});

	test('getBrowserFlags: only the flags Fita marks for the browser; with a server that does not say, none', async () => {
		ingest.rules = [toggle('new-checkout', true), toggle('internal-limits', false)];
		start();
		await client.ready(2000);
		expect(Object.keys(client.withUser('u_1', () => client.getBrowserFlags()))).toEqual([
			'new-checkout'
		]);
		await client.close(500);

		ingest.rules = [toggle('new-checkout'), toggle('internal-limits')];
		start();
		await client.ready(2000);
		expect(client.getBrowserFlags()).toEqual({});
		expect(warnings.join('\n')).toMatch(/browser/);
	});

	test('getAllFlags takes no browser option: the browser has a call of its own', async () => {
		ingest.rules = [toggle('new-checkout', true), toggle('internal-limits', false)];
		start();
		await client.ready(2000);
		// an option that no longer exists does not turn the server's call into the browser's, nor the other way
		const all = (client.getAllFlags as (o?: unknown) => Record<string, unknown>)({ browser: true });
		expect(Object.keys(all).sort()).toEqual(['internal-limits', 'new-checkout']);
	});

	test('without the rules, an empty object', () => {
		start();
		expect(client.getAllFlags()).toEqual({});
		expect(client.getBrowserFlags()).toEqual({});
	});
});

describe('toHtmlJson (the flags in the page, safely)', () => {
	const evil = {
		'new-checkout': { variant: 'on', value: '</script><script>alert(document.domain)</script>' },
		'with-lines': { variant: 'a', value: 'one\u2028two\u2029three & <!-- -->' }
	};

	test('nothing in the output can close the script tag or open a comment', () => {
		const out = toHtmlJson(evil);
		expect(out).not.toMatch(/[<>&\u2028\u2029]/);
		expect(out.toLowerCase()).not.toContain('</script');
	});

	test('it reads back as the same value, as JSON and as JavaScript', () => {
		const out = toHtmlJson(evil);
		expect(JSON.parse(out)).toEqual(evil);
		expect(runInNewContext(`(${out})`)).toEqual(evil);
	});

	test('what JSON cannot say becomes null, and the call never throws', () => {
		const loop: Record<string, unknown> = {};
		loop['self'] = loop;
		expect(toHtmlJson(undefined)).toBe('null');
		expect(toHtmlJson(loop)).toBe('null');
	});
});
