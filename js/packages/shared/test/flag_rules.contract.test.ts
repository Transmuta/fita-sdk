// The rules contract (`contract/flag_rules.json`): which bodies of GET /v1/flags/rules a server SDK may use.
import { readFileSync } from 'node:fs';
import { describe, expect, test } from 'vitest';

import { readRules } from '../src/flags.ts';

type Contract = { cases: { name: string; body: unknown; expected: { keys: string[] | null } }[] };

const contract = JSON.parse(
	readFileSync(new URL('../../../../contract/flag_rules.json', import.meta.url), 'utf8')
) as Contract;

describe('the rules contract', () => {
	test.each(contract.cases)('$name', ({ body, expected }) => {
		const read = readRules(body);
		expect(read === undefined ? null : read.map((flag) => flag.key)).toEqual(expected.keys);
	});

	test('the file covers the refusal and the body from before the field', () => {
		expect(contract.cases.some((c) => c.expected.keys === null)).toBe(true);
		expect(contract.cases.some((c) => !('schema' in (c.body as object)))).toBe(true);
	});
});
