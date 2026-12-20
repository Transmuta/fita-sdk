// The text contract (contract/text.json): what goes out is always valid Unicode, because a broken character in the
// JSON makes Fita reject the whole request. Here, only the UTF-16 cases, which is how JavaScript stores text.
import { readFileSync } from 'node:fs';
import { describe, expect, test } from 'vitest';

import { cut, wellFormedJson } from '../src/text.ts';
import { Lane } from '../src/transport.ts';

const T = JSON.parse(
	readFileSync(new URL('../../../../contract/text.json', import.meta.url), 'utf8')
) as {
	cut: { name: string; text: string; units: string; max: number; expected: string }[];
	broken: { name: string; utf16?: number[]; expected: string }[];
};

describe('contract: text', () => {
	test.each(T.cut.filter((c) => c.units === 'utf16'))('cut: $name', ({ text, max, expected }) => {
		expect(cut(text, max)).toBe(expected);
	});

	test.each(T.broken.filter((c) => c.utf16))(
		'already broken: $name',
		async ({ utf16, expected }) => {
			const text = String.fromCharCode(...utf16!);
			const item = { message: text, fields: { [text]: [text] } };
			const json = wellFormedJson(JSON.stringify(item));
			const fixed = { message: expected, fields: { [expected]: [expected] } };
			expect(JSON.parse(json)).toEqual(fixed);
			// the size in bytes doesn't change: the `length` of the error envelope is written before
			expect(Buffer.byteLength(json)).toBe(Buffer.byteLength(JSON.stringify(item)));

			// and the queue of every request fixes it, without touching the good item in the batch
			const sent: string[] = [];
			const lane = new Lane({
				maxItems: 10,
				maxBytes: 10_000,
				maxBuffer: 10_000,
				intervalMs: 1000,
				send: async (items) => (sent.push(...items), { ok: true }),
				onRefused: () => {}
			});
			lane.push('{"message":"good"}', 1);
			lane.push(JSON.stringify(item), 1);
			expect(await lane.flush(1000)).toBe(true);
			expect(sent.map((s) => JSON.parse(s) as unknown)).toEqual([{ message: 'good' }, fixed]);
		}
	);
});
