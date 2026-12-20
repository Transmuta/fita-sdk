import { describe, expect, test } from 'vitest';

import { batchOptions, checkRegion, fraction, readLevel } from '../src/options.ts';

const defaults = { intervalMs: 1000, maxItems: 500, maxBytes: 1024 * 1024 };
const batch = (input: unknown) => {
	const warnings: string[] = [];
	return { batch: batchOptions(input, defaults, (m) => warnings.push(m)), warnings };
};

describe('the init batch', () => {
	test('without the option, the default; what is not an object becomes the default, with a warning', () => {
		expect(batch(undefined)).toEqual({ batch: defaults, warnings: [] });
		const wrong = batch(500);
		expect(wrong.batch).toEqual(defaults);
		expect(wrong.warnings.join()).toContain('must be { intervalMs, maxItems, maxBytes }');
	});

	test('a value that is not a number keeps the default, and the others count', () => {
		const { batch: got, warnings } = batch({ maxItems: '10', intervalMs: 500, maxBytes: NaN });
		expect(got).toEqual({ ...defaults, intervalMs: 500 });
		expect(warnings).toHaveLength(2);
		expect(warnings.join()).toContain('batch.maxItems must be a number');
	});
});

test("a region that does not even become text only warns: the key's is used", () => {
	const warnings: string[] = [];
	checkRegion(Object.create(null), 'br', (m) => warnings.push(m));
	expect(warnings.join()).toContain("using the key's, br");
});

test('the fraction goes from 0 to 1, and what is not a number is not a fraction', () => {
	expect([0.25, '0.5', 7, -1].map(fraction)).toEqual([0.25, 0.5, 1, 0]);
	expect(['', 'half', NaN, null, {}].map(fraction)).toEqual(Array(5).fill(undefined));
});

test("the log level: the one asked for, or the environment's default with a warning", () => {
	const warnings: string[] = [];
	const level = (asked: unknown, env = 'production') =>
		readLevel(asked, env, (m) => warnings.push(m));
	expect([level(undefined), level(undefined, 'staging'), level('error')]).toEqual([
		'info',
		'debug',
		'error'
	]);
	expect(warnings).toEqual([]);
	expect([level('toString'), level(null, 'development'), level(Object.create(null))]).toEqual([
		'info',
		'debug',
		'info'
	]);
	expect(warnings.map((w) => /"(.*)"/.exec(w)![1])).toEqual(['toString', 'null', '[unreadable]']);
});
