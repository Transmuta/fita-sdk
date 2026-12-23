// A log line written as JSON (contract/log-lines.json): through the console, it becomes a log with its own message,
// level and fields, and not a message with the whole JSON in it. pino and bunyan read the same names.
import { readFileSync } from 'node:fs';
import { afterEach, beforeEach, describe, expect, test } from 'vitest';

import { createClient } from '../src/client.ts';
import { sendRecord } from '../src/records.ts';
import {
	LEVEL_NAMES,
	LEVEL_OF_NAME,
	MESSAGE_NAMES,
	TIME_NAMES
} from '../../shared/src/log-lines.ts';
import type { Fita, Level } from '../src/types.ts';
import { fakeIngest, type FakeIngest } from './server.ts';

const KEY = 'fita_br_sec_test1234567890';

type Case = {
	name: string;
	line: string;
	level: Level;
	expected: { message: string; level: Level; fields: Record<string, unknown> | null };
};
const contract = JSON.parse(
	readFileSync(new URL('../../../../contract/log-lines.json', import.meta.url), 'utf8')
) as {
	max_bytes: number;
	cases: Case[];
	names: { message: string[]; level: string[]; time: string[]; levels: Record<string, Level> };
};

// the console method that writes at each level
const METHOD = { debug: 'debug', info: 'log', warn: 'warn', error: 'error' } as const;
// what the SDK itself puts in every log, which isn't the app's field
const OWN = new Set(['dt', 'level', 'message', 'service', 'env', 'release', 'logger']);

let ingest: FakeIngest;
let client: Fita;

const quiet = (): Console =>
	({ debug() {}, log() {}, info() {}, warn() {}, error() {} }) as unknown as Console;

function start(console: Console): Fita {
	client = createClient({ console });
	client.init({
		key: KEY,
		host: ingest.url,
		env: 'test',
		logLevel: 'debug',
		console: true,
		flushOnExit: false,
		captureUncaught: false,
		service: 'web'
	});
	return client;
}

async function sent(): Promise<Record<string, unknown>[]> {
	await client.flush(2000);
	return (await ingest.waitFor('/v1/logs')).flatMap(
		(req) => JSON.parse(req.body) as Record<string, unknown>[]
	);
}

const appFields = (log: Record<string, unknown>) =>
	Object.fromEntries(Object.entries(log).filter(([name]) => !OWN.has(name)));

beforeEach(async () => {
	for (const name of Object.keys(process.env))
		if (name.startsWith('FITA_')) delete process.env[name];
	ingest = await fakeIngest();
});

afterEach(async () => {
	await client?.close(500);
	await ingest.close();
});

describe('the names, the same as the contract and as Fita at the door', () => {
	test('of the message, the level and the time, in order', () => {
		expect([...MESSAGE_NAMES]).toEqual(contract.names.message);
		expect([...LEVEL_NAMES]).toEqual(contract.names.level);
		expect([...TIME_NAMES]).toEqual(contract.names.time);
	});

	test('of each logger level', () => {
		expect({ ...LEVEL_OF_NAME }).toEqual(contract.names.levels);
	});
});

describe('the contract, through the console', () => {
	for (const c of contract.cases)
		test(c.name, async () => {
			const console = quiet();
			start(console);
			console[METHOD[c.level]](c.line);
			const [log] = await sent();
			expect(log).toMatchObject({ message: c.expected.message, level: c.expected.level });
			expect(appFields(log!)).toEqual(c.expected.fields ?? {});
		});
});

describe('the console', () => {
	test('a line over the limit stays as text, unread', async () => {
		const console = quiet();
		start(console);
		const line = JSON.stringify({ message: 'big', pad: 'x'.repeat(contract.max_bytes) });
		console.log(line);
		const [log] = await sent();
		expect(log!['message']).not.toBe('big');
		expect(log!['pad']).toBeUndefined();
	});

	test('only a line written alone: with more arguments, it is the usual text', async () => {
		const console = quiet();
		start(console);
		console.log('payload %s', '{"message":"x"}');
		const [log] = await sent();
		expect(log!['message']).toBe('payload {"message":"x"}');
	});

	test("the SDK's own fields win over the app's with the same name", async () => {
		const console = quiet();
		start(console);
		console.log(JSON.stringify({ message: 'x', service: 'other', logger: 'mine' }));
		const [log] = await sent();
		expect(log).toMatchObject({ message: 'x', service: 'web', logger: 'console' });
	});
});

describe('pino and bunyan records', () => {
	test("'message' and 'severity' count as 'msg' and 'level'", async () => {
		start(quiet());
		sendRecord(
			client,
			JSON.stringify({ message: 'from message', severity: 'warning', n: 1 }),
			'pino'
		);
		const [log] = await sent();
		expect(log).toMatchObject({ message: 'from message', level: 'warn', n: 1, logger: 'pino' });
		expect(log!['severity']).toBeUndefined();
	});

	test('the numeric level and msg, as before', async () => {
		start(quiet());
		sendRecord(client, { level: 40, msg: 'slow', pid: 1, hostname: 'h', ms: 900 }, 'bunyan');
		const [log] = await sent();
		expect(log).toMatchObject({ message: 'slow', level: 'warn', ms: 900 });
		expect(log!['pid']).toBeUndefined();
	});
});
