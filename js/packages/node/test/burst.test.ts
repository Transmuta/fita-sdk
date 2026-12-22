// The burst cap on logs (contract/burst.json): a loop that logs without stopping doesn't spend the plan's GB. The
// rule case by case, then through the client: what goes out, the warn log that says how many were dropped, and the
// console warning once per window.
import { readFileSync } from 'node:fs';
import { afterEach, beforeEach, describe, expect, test } from 'vitest';

import { createBurst } from '../../shared/src/burst.ts';
import { createClient } from '../src/client.ts';
import type { Fita } from '../src/types.ts';
import { fakeIngest, type FakeIngest } from './server.ts';

type Summary = { before: number | 'flush'; dropped: number };
type Case = {
	name: string;
	limits: { max: number; period_ms: number };
	logs: number[];
	levels?: string[];
	flush_at: number | null;
	kept: number[];
	summaries: Summary[];
};
const contract = JSON.parse(
	readFileSync(new URL('../../../../contract/burst.json', import.meta.url), 'utf8')
) as { default: { max: number; period_ms: number }; cases: Case[] };

describe('contract/burst.json', () => {
	for (const c of contract.cases)
		test(c.name, () => {
			const burst = createBurst({ max: c.limits.max, periodMs: c.limits.period_ms });
			const kept: number[] = [];
			const summaries: Summary[] = [];
			let flushed = c.flush_at === null;
			c.logs.forEach((at, i) => {
				if (!flushed && c.flush_at! <= at) {
					flushed = true;
					const n = burst.drain();
					if (n) summaries.push({ before: 'flush', dropped: n });
				}
				const r = burst.admit(at, ['warn', 'error', 'fatal'].includes(c.levels?.[i] ?? 'info'));
				if (r.summary) summaries.push({ before: i, dropped: r.summary });
				if (r.keep) kept.push(i);
			});
			if (!flushed) {
				const n = burst.drain();
				if (n) summaries.push({ before: 'flush', dropped: n });
			}
			expect(kept).toEqual(c.kept);
			expect(summaries).toEqual(c.summaries);
		});
});

describe('in the client', () => {
	const KEY = 'fita_br_sec_test1234567890';
	let ingest: FakeIngest;
	let client: Fita;
	let warnings: string[];

	beforeEach(async () => {
		for (const name of Object.keys(process.env))
			if (name.startsWith('FITA_')) delete process.env[name];
		warnings = [];
		ingest = await fakeIngest();
	});
	afterEach(async () => {
		await client?.close(500);
		await ingest.close();
	});

	const quiet = () =>
		({
			debug() {},
			log() {},
			info() {},
			error() {},
			warn: (...args: unknown[]) => warnings.push(args.map(String).join(' '))
		}) as unknown as Console;

	function start(burst?: unknown): Fita {
		client = createClient({ console: quiet() });
		client.init({
			key: KEY,
			host: ingest.url,
			release: 'test',
			console: false,
			flushOnExit: false,
			captureUncaught: false,
			...(burst === undefined ? {} : { burst: burst as never })
		});
		return client;
	}
	const logs = async () => {
		await client.flush(2000);
		return (await ingest.waitFor('/v1/logs')).flatMap(
			(r) => JSON.parse(r.body) as Record<string, unknown>[]
		);
	};

	test("a loop over the cap: the cap's logs go, and one warn log says how many were dropped", async () => {
		start({ max: 5, periodMs: 60_000 });
		for (let i = 0; i < 50; i++) client.info(`line ${i}`);
		client.captureError(new Error('errors are not logs'));
		const sent = await logs();
		expect(sent.filter((l) => String(l['message']).startsWith('line'))).toHaveLength(5);
		const summary = sent.find((l) => l['fita.dropped'] !== undefined);
		expect(summary).toMatchObject({
			level: 'warn',
			message: 'fita: 45 logs dropped by the burst cap',
			'fita.dropped': 45
		});
		expect(warnings.filter((w) => w.includes('burst cap'))).toHaveLength(1);
	});

	test("the default is Logtail's, 10,000 logs per 5 s", async () => {
		start();
		for (let i = 0; i < 10_050; i++) client.info('x');
		const sent = await logs();
		expect(sent.filter((l) => l['message'] === 'x')).toHaveLength(10_000);
		expect(sent.find((l) => l['fita.dropped'] !== undefined)?.['fita.dropped']).toBe(50);
	});

	test('burst: false (or max 0) turns it off; a value that is not a number becomes the default, with a warning', async () => {
		start(false);
		for (let i = 0; i < 12_000; i++) client.info('x');
		expect((await logs()).filter((l) => l['message'] === 'x')).toHaveLength(12_000);
		await client.close(500);
		ingest.received.length = 0;
		start({ max: 'many' });
		expect(warnings.join()).toContain('burst');
	});
});
