// The client's flags: the cohort, which only the API knows, the failures when fetching and what they answer after
// `close`.
import { afterEach, beforeEach, describe, expect, test } from 'vitest';

import { createClient } from '../src/client.ts';
import type { Fita, Options } from '../src/types.ts';
import { fakeIngest, type FakeIngest } from './server.ts';

let ingest: FakeIngest;
let client: Fita;
let warnings: string[];
/** What `POST /v1/flags` answers; `undefined`, a 500. */
let cohort: unknown;
let asked: unknown[];

const everyone = { who: { kind: 'everyone' }, percent: 100, split: { on: 100 } };
const toggle = (key: string, rules: unknown[]) => ({
	key,
	kind: 'toggle',
	variants: [{ key: 'off' }, { key: 'on' }],
	fallback: 'off',
	on: true,
	rules,
	rest: 'off'
});
const vip = { who: { kind: 'cohort', value: 'vip' }, percent: 100, split: { off: 100 } };

function start(o: Options = {}): void {
	const quiet = () => {};
	client = createClient({
		console: {
			debug: quiet,
			log: quiet,
			info: quiet,
			warn: (...args: unknown[]) => warnings.push(args.join(' ')),
			error: quiet
		} as unknown as Console,
		fetch: async (url, init) => {
			if (!(url as string).endsWith('/v1/flags')) return fetch(url, init);
			asked.push(JSON.parse(init!.body as string));
			return cohort === undefined
				? new Response(null, { status: 500 })
				: Response.json({ flags: cohort });
		}
	});
	client.init({
		release: 'test',
		key: 'fita_br_sec_test1234567890',
		host: ingest.url,
		console: false,
		flushOnExit: false,
		captureUncaught: false,
		metrics: 'off',
		...o
	});
}
const as = (id: string, name: string, fallback: boolean) =>
	client.withUser(id, () => client.flag(name, fallback));
const tick = () => new Promise((r) => setTimeout(r, 20));

beforeEach(async () => {
	warnings = [];
	asked = [];
	cohort = { 'by-cohort': { variant: 'off', value: '' } };
	ingest = await fakeIngest();
	// without the cohort, the rule below matches and answers `on`; with the cohort, the API answers `off`
	ingest.rules = [toggle('simple', [everyone]), toggle('by-cohort', [vip, everyone])];
});
afterEach(async () => {
	await client.close(500);
	await ingest.close();
});

describe('the cohort rule', () => {
	test('decides without the cohort until Fita answers, and asks only once per user', async () => {
		start();
		await client.ready(2000);
		expect(as('u1', 'by-cohort', false)).toBe(true);
		expect(as('u1', 'by-cohort', false)).toBe(true);
		await tick();
		expect(as('u1', 'by-cohort', true)).toBe(false);
		expect(asked).toEqual([{ env: 'production', context: { id: 'u1' } }]);
		// without a user, there is no cohort to ask about
		expect(client.flag('by-cohort', false)).toBe(true);
		expect(asked).toHaveLength(1);
	});

	test('Fita failed: the rule without the cohort applies, and it asks again next time', async () => {
		cohort = undefined;
		start();
		await client.ready(2000);
		expect(as('u1', 'by-cohort', false)).toBe(true);
		await tick();
		expect(as('u1', 'by-cohort', false)).toBe(true);
		expect(asked).toHaveLength(2);
	});

	test('the email and company from identify go in the question; what does not become JSON does not block the user', async () => {
		start();
		await client.ready(2000);
		client.withUser('u1', () => {
			client.identify('u1', { email: 'ana@example.com', company: 'Shop X' });
			client.flag('by-cohort', false);
		});
		expect(asked).toEqual([
			{ env: 'production', context: { id: 'u1', email: 'ana@example.com', company: 'Shop X' } }
		]);
		client.withUser('u2', () => {
			client.identify('u2', { company: 10n as unknown as string });
			expect(client.flag('by-cohort', false)).toBe(true);
		});
		expect(as('u2', 'by-cohort', false)).toBe(true);
		expect(asked).toHaveLength(2);
	});
});

// docs/new-language.md: an app that is shutting down doesn't change behavior halfway through
describe('after close', () => {
	beforeEach(async () => {
		start();
		await client.ready(2000);
		as('known', 'by-cohort', false);
		await tick();
		await client.close(500);
		asked.length = 0;
	});

	test('a flag without a cohort rule decides with the last rules, with or without a user', () => {
		for (const fallback of [true, false]) {
			expect(client.flag('simple', fallback)).toBe(true);
			expect(as('new', 'simple', fallback)).toBe(true);
		}
		expect(client.variant('simple', 'x')).toBe('on');
	});

	test('a flag that does not exist answers the fallback', () => {
		expect(client.flag('does-not-exist', true)).toBe(true);
		expect(client.flag('does-not-exist', false)).toBe(false);
	});

	test('with a cohort rule: without a user, decides without the cohort; with the answer in memory (60 s), that one is used', () => {
		expect(client.flag('by-cohort', false)).toBe(true);
		expect(as('known', 'by-cohort', true)).toBe(false);
	});

	test('with a cohort rule and a new user: from the first call decides without the cohort, with no warning and no network', async () => {
		const sent = ingest.received.length;
		for (const fallback of [false, true]) {
			expect(as('new', 'by-cohort', fallback)).toBe(true);
			expect(as('new', 'by-cohort', fallback)).toBe(true);
		}
		await client.flush(200);
		await tick();
		expect(warnings).toEqual([]);
		expect(asked).toEqual([]);
		// not even the exposure goes out
		expect(ingest.received).toHaveLength(sent);
	});

	test('ready answers at once: true if the rules had already arrived', async () => {
		expect(await client.ready(60_000)).toBe(true);
	});
});

describe('fetching the rules', () => {
	test('with the key rejected, warns once and does not insist', async () => {
		ingest.status['/v1/flags/rules'] = 403;
		start({ flagsIntervalMs: 10 });
		expect(await client.ready(150)).toBe(false);
		expect(ingest.received.filter((r) => r.path === '/v1/flags/rules')).toHaveLength(1);
		expect(warnings.join()).toContain('flags: rejected (flags)');
	});

	test('a rule that does not have the shape of a rule is ignored, and the others apply', async () => {
		ingest.rules = [null, 'garbage', { key: 'malformed' }, toggle('simple', [everyone])];
		start();
		expect(await client.ready(2000)).toBe(true);
		expect(client.flag('malformed', true)).toBe(true);
		expect(client.flag('simple', false)).toBe(true);
	});

	test('Fita is asked again after a failure, and the rules arrive', async () => {
		ingest.status['/v1/flags/rules'] = 500;
		start();
		await ingest.waitFor('/v1/flags/rules');
		delete ingest.status['/v1/flags/rules'];
		expect(await client.ready(3000)).toBe(true);
		expect(client.flag('simple', false)).toBe(true);
	});

	test('ready(Infinity) waits for the rules, and does not end at once', async () => {
		ingest.status['/v1/flags/rules'] = 500;
		start();
		const ready = client.ready(Infinity);
		await ingest.waitFor('/v1/flags/rules');
		delete ingest.status['/v1/flags/rules'];
		expect(await ready).toBe(true);
	});

	test('rules in schema 1 apply', async () => {
		ingest.schema = 1;
		start();
		expect(await client.ready(2000)).toBe(true);
		expect(client.flag('simple', false)).toBe(true);
	});

	test('rules in a newer schema are not used: the fallback answers, one warning, and no ETag is kept', async () => {
		ingest.schema = 2;
		start({ flagsIntervalMs: 20 });
		await ingest.waitFor('/v1/flags/rules', 3);
		expect(client.flag('simple', false)).toBe(false);
		expect(warnings.filter((w) => w.includes('schema'))).toHaveLength(1);
		const asks = ingest.received.filter((r) => r.path === '/v1/flags/rules');
		expect(asks.every((r) => r.headers['if-none-match'] === undefined)).toBe(true);
	});

	test('rules in a newer schema after good ones: the last good rules stay', async () => {
		ingest.schema = 1;
		start({ flagsIntervalMs: 20 });
		expect(await client.ready(2000)).toBe(true);
		ingest.schema = 2;
		ingest.etag = '"v2"';
		ingest.rules = [toggle('simple', [])];
		const before = ingest.received.filter((r) => r.path === '/v1/flags/rules').length;
		await ingest.waitFor('/v1/flags/rules', before + 2);
		expect(client.flag('simple', false)).toBe(true);
		expect(warnings.join()).toContain('schema');
	});

	test('in development, ready does not wait: there are no rules to arrive', async () => {
		start({ env: 'development' });
		expect(await client.ready(60_000)).toBe(false);
		expect(ingest.received).toEqual([]);
	});
});
