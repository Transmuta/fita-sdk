// The client's flags: the cohort, which only the API knows, the failures when fetching and what they answer after
// `close`.
import { createServer } from 'node:http';
import type { AddressInfo } from 'node:net';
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

function start(o: Options = {}, flagsIntervalMs?: number): void {
	const quiet = () => {};
	client = createClient({
		...(flagsIntervalMs === undefined ? {} : { flagsIntervalMs }),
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

describe('the exposure', () => {
	const exposed = async () => {
		await client.flush(2000);
		return ingest.received
			.filter((r) => r.path === '/v1/events')
			.flatMap((r) => JSON.parse(r.body) as Record<string, unknown>[])
			.filter((e) => e['type'] === 'exposure')
			.map((e) => [e['person_id'], e['flag'], e['variant']]);
	};

	test('of a cohort rule only counts once Fita said the cohorts: the variant that stays, never the one before', async () => {
		start();
		await client.ready(2000);
		expect(as('u1', 'by-cohort', false)).toBe(true);
		await tick();
		expect(as('u1', 'by-cohort', true)).toBe(false);
		expect(as('u1', 'by-cohort', true)).toBe(false);
		expect(await exposed()).toEqual([['u1', 'by-cohort', 'off']]);
	});

	test('of a user whose variant changed counts in the new one too, once', async () => {
		start({}, 20);
		await client.ready(2000);
		as('u1', 'simple', false);
		ingest.etag = '"v2"';
		ingest.rules = [toggle('simple', [])];
		while (as('u1', 'simple', false)) await tick();
		as('u1', 'simple', false);
		expect(await exposed()).toEqual([
			['u1', 'simple', 'on'],
			['u1', 'simple', 'off']
		]);
	});
});

describe('fetching the rules', () => {
	test.each([
		[0, 'from 1000 to 3600000: using 1000'],
		[-5, 'using 1000'],
		[Infinity, 'using 3600000'],
		[NaN, 'must be a number: using the default'],
		['30s' as never, 'must be a number: using the default']
	])('flagsIntervalMs %s does not hammer Fita, and warns', async (flagsIntervalMs, warning) => {
		start({ flagsIntervalMs });
		expect(await client.ready(2000)).toBe(true);
		await new Promise((r) => setTimeout(r, 150));
		expect(ingest.received.filter((r) => r.path === '/v1/flags/rules')).toHaveLength(1);
		expect(warnings.join()).toContain(warning);
	});

	test('with the key rejected, warns once and does not insist', async () => {
		ingest.status['/v1/flags/rules'] = 403;
		start({}, 10);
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
		start({}, 20);
		await ingest.waitFor('/v1/flags/rules', 3);
		expect(client.flag('simple', false)).toBe(false);
		expect(warnings.filter((w) => w.includes('schema'))).toHaveLength(1);
		const asks = ingest.received.filter((r) => r.path === '/v1/flags/rules');
		expect(asks.every((r) => r.headers['if-none-match'] === undefined)).toBe(true);
	});

	test('rules in a newer schema after good ones: the last good rules stay', async () => {
		ingest.schema = 1;
		start({}, 20);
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

describe('rules by property and by device (contract/person.json)', () => {
	const rule = (who: object) => ({ who, percent: 100, split: { on: 100 } });
	const property = (op: string) => rule({ kind: 'property', prop: 'plan', op, value: 'pro' });

	beforeEach(async () => {
		ingest.rules = [
			toggle('pro', [property('=')]),
			toggle('not-pro', [property('!=')]),
			toggle('phone', [rule({ kind: 'device', value: 'mobile' })]),
			toggle('by-cohort', [vip, everyone])
		];
		start({ keepProperties: ['plan'] });
		await client.ready();
	});
	const both = () => [client.flag('pro', false), client.flag('not-pro', false)];

	test('withUser says the properties, and each request has its own', () => {
		expect(client.withUser('u1', { properties: { plan: 'pro' } }, both)).toEqual([true, false]);
		expect(client.withUser('u1', { properties: { plan: 'free' } }, both)).toEqual([false, true]);
		expect(client.withUser('u1', both)).toEqual([false, true]);
	});

	test('identify says them too, inside withUser, and joins them to the ones already said', () => {
		client.withUser('u1', { properties: { seats: 3 } }, () => {
			client.identify('u1', { properties: { plan: 'pro' } });
			expect(both()).toEqual([true, false]);
		});
	});

	test('identify only sends the ones in keepProperties; withUser sends none', async () => {
		client.withUser('u1', { properties: { plan: 'pro', phone: '+55' } }, () => {
			client.identify('u1', { company: 'Shop X', properties: { plan: 'pro', phone: '+55' } });
		});
		await client.flush(1000);
		const events = (await ingest.waitFor('/v1/events')).flatMap((r) => JSON.parse(r.body));
		expect(events).toHaveLength(1);
		expect(events[0].traits).toEqual({ company: 'Shop X', properties: { plan: 'pro' } });
	});

	test('the device comes from the request, and the one the app says wins', async () => {
		const seen: boolean[][] = [];
		const server = createServer((_req, res) => {
			seen.push([
				client.withUser('u1', () => client.flag('phone', false)),
				client.withUser('u1', { device: 'desktop' }, () => client.flag('phone', false))
			]);
			res.end();
		});
		await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
		const { port } = server.address() as AddressInfo;
		const agent = 'Mozilla/5.0 (iPhone; CPU iPhone OS 18_2 like Mac OS X) Mobile/15E148';
		for (const ua of [agent, 'Mozilla/5.0 (Windows NT 10.0)'])
			await fetch(`http://127.0.0.1:${port}/`, { headers: { 'user-agent': ua } });
		await new Promise((resolve) => server.close(resolve));
		expect(seen).toEqual([
			[true, false],
			[false, false]
		]);
	});

	test('the answer about a cohort is for the user as they were: with another plan, asks again', async () => {
		const ask = (plan: string) =>
			client.withUser('u1', { properties: { plan } }, () => client.flag('by-cohort', false));
		ask('free');
		await tick();
		ask('free');
		ask('pro');
		await tick();
		expect(asked.map((a) => (a as { context: object }).context)).toEqual([
			{ id: 'u1', properties: { plan: 'free' } },
			{ id: 'u1', properties: { plan: 'pro' } }
		]);
	});
});
