// The password of an object that became text goes out through no door: the message, the app's logger, the error, the
// field, the console, the event, the label and the span. The rule for text is in the contract
// (shared/test/contract.test.ts); here we prove that every path goes through it.
import bunyan from 'bunyan';
import pino from 'pino';
import winston from 'winston';
import { afterEach, beforeEach, expect, test } from 'vitest';

import { registry, SINK } from '../../shared/src/tracing-link.ts';
import { fitaBunyan } from '../src/bunyan.ts';
import { createClient } from '../src/client.ts';
import { fitaPino } from '../src/pino.ts';
import type { Fita, Options } from '../src/types.ts';
import { fitaWinston } from '../src/winston.ts';
import { fakeIngest, type FakeIngest } from './server.ts';

const SECRET = 'must-not-leak';
const account = { order: 7, account: { password: SECRET, enrollment: SECRET } };
const json = JSON.stringify(account);
const clean = '{"order":7,"account":{"password":"[redacted]","enrollment":"[redacted]"}}';
// how Node writes the object
const shown = "{\n  order: 7,\n  account: { password: '[redacted]', enrollment: '[redacted]' }\n}";

let ingest: FakeIngest;
let client: Fita;
let out: Console;

function start(o: Options = {}): void {
	out = { ...console, debug() {}, log() {}, info() {}, warn() {}, error() {} };
	client = createClient({ console: out });
	client.init({
		key: 'fita_br_sec_test1234567890',
		host: ingest.url,
		flushOnExit: false,
		captureUncaught: false,
		metrics: 'app',
		redact: ['enrollment'],
		...o
	});
}

async function bodies(path: string): Promise<string[]> {
	await client.flush(2000);
	const all = ingest.received.filter((r) => r.path === path).map((r) => r.body);
	expect(all.join()).not.toContain(SECRET);
	return all;
}
const logs = async () =>
	(await bodies('/v1/logs')).flatMap((body) => JSON.parse(body) as Record<string, unknown>[]);
const messages = async () => (await logs()).map((l) => l['message']);

beforeEach(async () => {
	ingest = await fakeIngest();
	start();
});
afterEach(async () => {
	await client.close(500);
	await ingest.close();
});

test('the message and the field, as an object or already as text', async () => {
	client.info(`login ${json}`, { body: json, [json]: 1 });
	client.info(account as never);
	const [first, second] = await logs();
	expect(first).toMatchObject({ message: `login ${clean}`, body: clean, [clean]: '[redacted]' });
	expect(second!['message']).toBe(shown);
});

test('the captured console', async () => {
	out.log('login', json);
	out.warn(account);
	expect(await messages()).toEqual([`login ${clean}`, shown]);
});

test("the app's loggers", async () => {
	const toPino = pino({}, fitaPino(client));
	toPino.info(json);
	toPino.info(account);
	toPino.error(new Error(json));
	const toBunyan = bunyan.createLogger({
		name: 'shop',
		streams: [{ type: 'raw', stream: fitaBunyan(client) }]
	});
	toBunyan.info(json);
	toBunyan.info(account);
	const toWinston = winston.createLogger({ transports: [fitaWinston({}, client)] });
	toWinston.info(json);
	// winston puts the whole object in place of the message
	toWinston.info(account);
	toWinston.info({ message: account });
	const got = await logs();
	expect(got.map((l) => l['message'])).toEqual([clean, '', clean, clean, '', clean, shown, shown]);
	expect(got[1]!['account']).toEqual({ password: '[redacted]', enrollment: '[redacted]' });
});

test('the error: the message, the cause, the object in place of it and the fields', async () => {
	client.captureError(new Error(json, { cause: account }), { body: json });
	client.captureError(json);
	// they go together, and may arrive in any order
	const events = (await bodies('/api/1/envelope/')).map(
		(body) => JSON.parse(body.split('\n')[2]!) as Record<string, any>
	);
	events.sort((a, b) => b['exception'].values.length - a['exception'].values.length);
	expect(
		events.map((e) => (e['exception'].values as { value: string }[]).map((v) => v.value))
	).toEqual([[clean, clean], [clean]]);
	expect(events[0]!['extra']).toEqual({ body: clean });
});

test('the event, the metric and the span attribute', async () => {
	client.track(json, { body: json });
	client.metric(json, 1, { body: json });
	expect(registry[SINK]!.clean({ 'http.body': json })).toEqual({ 'http.body': clean });
	const [event] = JSON.parse((await bodies('/v1/events'))[0]!) as Record<string, unknown>[];
	expect(event).toMatchObject({ name: clean, properties: { body: clean } });
	await client.close(1000);
	const [metrics] = await bodies('/v1/metrics');
	expect(metrics).toContain(JSON.stringify({ name: clean }).slice(1, -1));
	expect(metrics).toContain(JSON.stringify({ stringValue: clean }));
});

test("a log with 250 fields goes out with the message, the level and the time, and 200 of the app's fields", async () => {
	const fields = Object.fromEntries(Array.from({ length: 250 }, (_, i) => [`c${i}`, i]));
	// an app field with the name of one of the SDK's loses, as always
	client.withUser('u1', () => client.error('full', { ...fields, level: 'mine', service: 'mine' }));
	const [line] = await logs();
	expect(line).toMatchObject({
		message: 'full',
		level: 'error',
		user_id: 'u1',
		env: 'production'
	});
	expect(line!['dt']).toEqual(expect.any(String));
	expect(line!['service']).not.toBe('mine');
	expect(Object.keys(line!).filter((name) => /^c\d+$/.test(name))).toHaveLength(200);
});
