// What a driver writes in a text and never leaves the app (contract/driver_text.json).

import { readFileSync } from 'node:fs';
import { expect, test } from 'vitest';

import { hideQueryValues, hideSpanQuery } from '../src/query-text.ts';
import { logStep } from '../src/trail.ts';
import { makePolicy, redactText } from '../src/redact.ts';

type Case = { name: string; input: string; expected: string };
type Span = { name: string; attributes: Record<string, string> };
type Pieces = [string, number][];
const C = JSON.parse(
	readFileSync(new URL('../../../../contract/driver_text.json', import.meta.url), 'utf8')
) as {
	passwords: Case[];
	rows: Case[];
	statements: Case[];
	queries: (Case & { system?: string; operation?: string })[];
	redis_commands: string[];
	redis_modules: string[];
	mongodb_commands: string[];
	mongodb_on_collection: string[];
	query_names: { name: string; system: string; span: string; query: string; expected: string }[];
	query_spans: { name: string; span: Span; expected: Span }[];
	query_cost: { name: string; system?: string; input: Pieces; expected: Pieces }[];
	steps: Case[];
	cost_max_ms: number;
	cost: { name: string; input: Pieces; expected: Pieces }[];
};
// no option lets it through
const policy = makePolicy({ patterns: false, allow: ['password'] });
const build = (pieces: Pieces) => pieces.map(([text, times]) => text.repeat(times)).join('');

test.each([...C.passwords, ...C.rows, ...C.statements])('$name', ({ input, expected }) => {
	expect(redactText(input, policy)).toBe(expected);
	expect(redactText(expected, policy)).toBe(expected);
});

test.each([
	...C.cost.map((c) => ({ ...c, hide: (text: string) => redactText(text, policy) })),
	...C.query_cost.map((c) => ({
		...c,
		hide: (text: string) => hideQueryValues(text, c.system ?? '')
	}))
])('the cost of $name', ({ input, expected, hide }) => {
	const text = build(input);
	let best = Infinity;
	for (let i = 0; i < 3; i++) {
		const start = performance.now();
		hide(text);
		best = Math.min(best, performance.now() - start);
	}
	expect(hide(text)).toBe(build(expected));
	expect(best).toBeLessThan(C.cost_max_ms);
});

test.each(C.queries)('a query: $name', ({ system = '', operation, input, expected }) => {
	expect(hideQueryValues(input, system, operation)).toBe(expected);
	expect(hideQueryValues(expected, system, operation)).toBe(expected);
});

test('the commands that stay', () => {
	const isRedis = (name: string) => hideQueryValues(`${name} ana`, 'redis') === `${name} ?`;
	const isMongo = (name: string) =>
		hideSpanQuery(name, { 'db.system': 'mongodb', 'db.operation': name }).name === name;
	const hasCollection = (name: string) =>
		hideQueryValues(`{"${name}":"ana"}`, 'mongodb') === `{"${name}":"ana"}`;
	expect(C.redis_commands.filter((name) => !isRedis(name))).toEqual([]);
	expect(C.redis_modules.filter((name) => !isRedis(`${name}.add`))).toEqual([]);
	expect(C.mongodb_commands.filter((name) => !isMongo(name))).toEqual([]);
	expect(C.mongodb_commands.filter(hasCollection)).toEqual(C.mongodb_on_collection);
});

test.each(C.query_spans)('a span: $name', ({ span, expected }) => {
	expect(hideSpanQuery(span.name, span.attributes)).toEqual(expected);
	expect(hideSpanQuery(expected.name, expected.attributes)).toEqual(expected);
});

test.each(C.query_names)('the name of a span: $name', ({ system, span, query, expected }) => {
	const old = hideSpanQuery(span, { 'db.system': system, 'db.statement': query });
	expect(old.name).toBe(expected);
	expect(hideSpanQuery(span, { 'db.system.name': system, 'db.query.text': query }).name).toBe(
		expected
	);
});

test('a span with no query stays as it is', () => {
	const attributes = { 'db.system': 'mysql', 'db.statement': 7 };
	expect(hideSpanQuery("it's 7", attributes)).toEqual({ name: "it's 7", attributes });
});

test('a query longer than what goes out is not read to its end', () => {
	const sql = hideQueryValues(`select ${'name, '.repeat(200_000)}'ana'`, 'postgresql');
	expect(sql.length).toBeLessThan(40_000);
	expect(hideQueryValues(`select '${'a'.repeat(200_000)}', name`, 'postgresql')).toBe(
		'select ?, name'
	);
});

test.each(C.steps)('a step of the trail: $name', ({ input, expected }) => {
	expect(logStep(input)).toBe(expected);
});
