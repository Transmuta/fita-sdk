// The contract shared by every SDK (contract/redact.json, keys.json and errors.json). Flags have a test of their own
// (flags.contract.test.ts). What depends on JS (cycles, a getter that throws, BigInt, the V8 stack) is in each
// module's tests.
import { readFileSync } from 'node:fs';
import { describe, expect, test } from 'vitest';

import { envelope, exceptionValues } from '../src/errors.ts';
import { parseKey, regionHost, safeHost } from '../src/keys.ts';
import { makePolicy, redact, redactItem, redactText, type RedactRule } from '../src/redact.ts';

const read = <T>(name: string): T =>
	JSON.parse(readFileSync(new URL(`../../../../contract/${name}`, import.meta.url), 'utf8')) as T;

/** Text in repeated pieces: `[text, times]`. */
type Pieces = [string, number][];
const join = (pieces: Pieces) => pieces.map(([text, times]) => text.repeat(times)).join('');
type Options = { fields?: (string | { regex: string })[]; allow?: string[]; patterns?: boolean };
const R = read<{
	text: { name: string; input: string; patterns: boolean; expected: string }[];
	fields: {
		name: string;
		options: Options;
		input: unknown;
		expected: unknown;
		released?: string[];
	}[];
	cost_max_ms: number;
	cost: { name: string; input: Pieces; expected: Pieces }[];
	objects: { name: string; options?: Options; input: string; expected: string }[];
	objects_cost: { name: string; input: Pieces; expected: Pieces }[];
	limits: { name: string; input: unknown; expected: unknown }[];
	ids: { name: string; type: string; input: unknown; expected: unknown }[];
	v2: {
		replaces: string[];
		text: { name: string; options?: Options; input: string; expected: string }[];
		objects: { name: string; options?: Options; input: string; expected: string }[];
		fields: {
			name: string;
			options: Options;
			input: unknown;
			expected: unknown;
			released: string[];
		}[];
	};
}>('redact.json');
// the rule's version 2: its cases take the place of the ones it names
const current = <T extends { name: string }>(cases: T[]) =>
	cases.filter((c) => !R.v2.replaces.includes(c.name));

const policyOf = (o: Options) =>
	makePolicy({
		...o,
		fields: (o.fields ?? []).map((f): RedactRule =>
			typeof f === 'string' ? f : new RegExp(f.regex)
		)
	});

describe('contract: redaction', () => {
	test.each(R.text)('text: $name', ({ input, patterns, expected }) => {
		expect(redactText(input, makePolicy({ patterns }))).toBe(expected);
	});

	test('version 2 replaces cases that exist', () => {
		const names = [...R.text, ...R.objects, ...R.fields].map((c) => c.name);
		expect(R.v2.replaces.filter((name) => !names.includes(name))).toEqual([]);
	});

	test.each(R.v2.text)('text, version 2: $name', ({ options, input, expected }) => {
		const policy = policyOf(options ?? {});
		expect(redactText(input, policy)).toBe(expected);
		expect(redactText(expected, policy)).toBe(expected);
	});

	test.each([...current(R.objects), ...R.v2.objects])(
		'object in the text: $name',
		({ options, input, expected }) => {
			const policy = policyOf(options ?? {});
			expect(redactText(input, policy)).toBe(expected);
			// the same text may come through again (the console, and then the log)
			expect(redactText(expected, policy)).toBe(expected);
		}
	);

	test.each([...R.cost, ...R.objects_cost])('time: $name', ({ input, expected }) => {
		const text = join(input);
		let best = Infinity;
		for (let i = 0; i < 3; i++) {
			const started = performance.now();
			expect(redactText(text, makePolicy())).toBe(join(expected));
			best = Math.min(best, performance.now() - started);
		}
		expect(best).toBeLessThan(R.cost_max_ms);
	});

	test.each([...current(R.fields), ...R.v2.fields])(
		'fields: $name',
		({ options, input, expected, released }) => {
			const policy = policyOf(options);
			expect(redact(input, policy)).toEqual(expected);
			expect(policy.released).toEqual(released ?? []);
		}
	);

	test.each(R.limits)('limits: $name', ({ input, expected }) => {
		expect(redact(input, makePolicy())).toEqual(expected);
	});

	test.each(R.ids)('ids: $name', ({ type, input, expected }) => {
		expect(redactItem(type, input, makePolicy())).toEqual(expected);
	});
});

const K = read<{
	keys: {
		input: string;
		expected: { error: true } | { value: string; region: string; kind: string };
	}[];
	hosts: { input: string; expected: string | null }[];
	regions: { region: string; expected: string }[];
}>('keys.json');

describe('contract: the key and the host', () => {
	test.each(K.keys)('key $input', ({ input, expected }) => {
		const got = parseKey(input);
		if ('error' in expected) expect(got).toHaveProperty('error');
		else expect(got).toEqual(expected);
	});

	test.each(K.hosts)('host $input', ({ input, expected }) => {
		expect(safeHost(input)).toBe(expected);
	});

	test.each(K.regions)('region $region', ({ region, expected }) => {
		expect(regionHost(region)).toBe(expected);
	});
});

const E = read<{
	chains: {
		name: string;
		chain: { type: string; value: string }[];
		expected: { type: string; value: string }[];
	}[];
	envelopes: { event: Record<string, unknown> & { event_id: string }; expected_length: number }[];
}>('errors.json');

describe('contract: the error', () => {
	test.each(E.chains)('chain: $name', ({ chain, expected }) => {
		// build it from the inside out: the last in the list is the deepest cause
		let error: Error | undefined;
		for (const link of [...chain].reverse()) {
			const next: Error = new Error(link.value, error ? { cause: error } : undefined);
			next.name = link.type;
			error = next;
		}
		expect(exceptionValues(error).map(({ type, value }) => ({ type, value }))).toEqual(expected);
	});

	test.each(E.envelopes)(
		'envelope: the length is in bytes ($expected_length)',
		({ event, expected_length }) => {
			const [, item, body] = envelope(event, { name: 't', version: '0' }).split('\n');
			expect(JSON.parse(item!)).toEqual({ type: 'event', length: Buffer.byteLength(body!) });
			expect(Buffer.byteLength(body!)).toBe(expected_length);
		}
	);
});
