// What the Node SDK gained against Sentry and PostHog (docs/node-gaps.md): `ignoreErrors`
// (contract/ignore_errors.json), `fita.span`, `wrapHandler` for function handlers, heartbeats through the Sentry
// check-in, and `getAllFlags` for the browser's bootstrap.
import { readFileSync } from 'node:fs';
import { afterEach, beforeEach, describe, expect, test } from 'vitest';

import { ignoreMatchers, isIgnored } from '../../shared/src/ignore.ts';
import { registry, TRACING, type TracingBridge } from '../../shared/src/tracing-link.ts';
import { createClient } from '../src/client.ts';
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
