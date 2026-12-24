// A burst of errors right before the process ends (contract/sending.json).
import { readFileSync } from 'node:fs';
import { expect, test } from 'vitest';

import { createClient } from '../src/client.ts';

const contract = JSON.parse(
	readFileSync(new URL('../../../../contract/sending.json', import.meta.url), 'utf8')
) as {
	errors_at_once: number;
	case: { errors: number; answer_ms: number; within_ms: number };
};

test('a burst of errors all arrives before the SDK closes', async () => {
	const { errors, answer_ms, within_ms } = contract.case;
	const arrived = new Set<string>();
	let now = 0;
	let most = 0;
	const client = createClient({
		fetch: (async (url: string) => {
			if (!url.includes('envelope')) return Response.json({ flags: [] });
			most = Math.max(most, ++now);
			await new Promise((r) => setTimeout(r, answer_ms));
			now--;
			arrived.add(`${arrived.size}`);
			return Response.json({});
		}) as typeof fetch
	});
	client.init({
		key: 'fita_br_sec_test1234567890',
		release: 'test',
		console: false,
		captureUncaught: false,
		flushOnExit: false,
		metrics: 'off'
	});
	for (let i = 0; i < errors; i++) client.captureError(new Error(`failure ${i}`));
	expect(await client.close(within_ms)).toBe(true);
	expect(arrived.size).toBe(errors);
	expect(most).toBe(contract.errors_at_once);
});
