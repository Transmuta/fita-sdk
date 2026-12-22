// The SHA-256 of the flags on the edge, without node:crypto (Workers only have the asynchronous crypto.subtle, and
// deciding a flag answers at once). The same bytes as Node's, for the standard vectors and random text, and the
// flags contract decided with it.
import { createHash, randomBytes } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { describe, expect, test } from 'vitest';

import { bucket, evaluate, type FlagContext, type FlagRules } from '../../shared/src/flags.ts';
import { sha256 } from '../../shared/src/sha256.ts';

const hex = (b: Uint8Array) => Buffer.from(b).toString('hex');
const node = (text: string) => createHash('sha256').update(text, 'utf8').digest('hex');

describe('sha256', () => {
	test('the standard vectors (FIPS 180-2)', () => {
		expect(hex(sha256(''))).toBe(
			'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855'
		);
		expect(hex(sha256('abc'))).toBe(
			'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'
		);
		expect(hex(sha256('abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq'))).toBe(
			'248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1'
		);
	});

	test("the same as Node's, at every length around a block and with any Unicode", () => {
		for (let n = 0; n < 200; n++) {
			const text = randomBytes(n).toString('base64').slice(0, n) + (n % 3 === 0 ? 'ção🚀' : '');
			expect(hex(sha256(text)), `length ${n}`).toBe(node(text));
		}
	});
});

type Case = { flag: FlagRules; context: FlagContext; expected: { variant: string; value: string } };
const contract = JSON.parse(
	readFileSync(new URL('../../../../contract/flags.json', import.meta.url), 'utf8')
) as { buckets: { bucket: number; id: string; key: string }[]; cases: Case[] };

describe('contract/flags.json, decided with it', () => {
	test('the buckets', () => {
		for (const b of contract.buckets)
			expect(bucket(sha256, b.key, b.id), `${b.key}/${b.id}`).toBe(b.bucket);
	});
	contract.cases.forEach((c, i) =>
		test(`case ${i}: ${c.flag.key} for ${JSON.stringify(c.context)}`, () => {
			expect(evaluate(sha256, c.flag, c.context)).toEqual(c.expected);
		})
	);
});
