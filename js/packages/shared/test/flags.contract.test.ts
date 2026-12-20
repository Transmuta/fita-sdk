// The flags contract (`contract/flags.json`): the answer to each case was computed by the API.
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { describe, expect, test } from 'vitest';

import { bucket, evaluate, type FlagContext, type FlagRules } from '../src/flags.ts';

type Contract = {
	buckets: { key: string; id: string; bucket: number }[];
	cases: {
		name: string;
		flag: FlagRules;
		context: FlagContext;
		expected: { variant: string; value: string };
	}[];
};

const contract = JSON.parse(
	readFileSync(new URL('../../../../contract/flags.json', import.meta.url), 'utf8')
) as Contract;
const sha256 = (text: string): Uint8Array => createHash('sha256').update(text, 'utf8').digest();

describe('the flags contract, computed by the API', () => {
	test.each(contract.buckets)('bucket of $key / $id', ({ key, id, bucket: expected }) => {
		expect(bucket(sha256, key, id)).toBe(expected);
	});

	test.each(contract.cases)('$name', ({ flag, context, expected }) => {
		expect(evaluate(sha256, flag, context)).toEqual(expected);
	});

	test('the file has real cases', () => {
		expect(contract.cases.length).toBeGreaterThan(50);
	});
});
