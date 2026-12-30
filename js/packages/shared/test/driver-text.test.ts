// What a driver writes in a text and never leaves the app (contract/driver_text.json).

import { readFileSync } from 'node:fs';
import { expect, test } from 'vitest';

import { hideQueryValues, hideSpanQuery } from '../src/query-text.ts';
import { isQueryLogger } from '../src/query-log.ts';
import { hideValues } from '../src/statement.ts';
import { logStep, makePolicy, redactItem, redactText } from '../src/redact.ts';
import { build, growthOf, type Growth, type Pieces } from './cost.ts';

type Case = { name: string; input: string; expected: string };
type Span = { name: string; attributes: Record<string, string> };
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
	query_loggers: string[];
	query_logs: (Case & { logger?: string })[];
	items: { name: string; type: string; input: unknown; expected: unknown }[];
	cost_growth: Growth;
	cost: { name: string; input: Pieces; expected: Pieces }[];
};
// no option lets it through
const policy = makePolicy({ patterns: false, allow: ['password'] });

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
	expect(hide(build(input))).toBe(build(expected));
	expect(growthOf(hide, input, C.cost_growth)).toBeLessThanOrEqual(C.cost_growth.max_ratio);
});

test('the measure of the cost sees a rule that is quadratic', () => {
	// each `ab` looks for an end that isn't there
	const quadratic = (text: string) => void text.replace(/ab[^z]*z/g, '');
	const linear = (text: string) => void text.split('ab');
	const { max_ratio } = C.cost_growth;
	expect(growthOf(quadratic, [['ab', 8000]], C.cost_growth)).toBeGreaterThan(max_ratio);
	expect(growthOf(linear, [['ab', 4000]], C.cost_growth)).toBeLessThanOrEqual(max_ratio);
});

test.each(C.query_logs)('the log of a query: $name', ({ logger, input, expected }) => {
	const hide = (message: string) =>
		(redactItem('log', { ...(logger && { logger }), message }, policy) as { message: string })
			.message;
	expect(hide(input)).toBe(expected);
	expect(hide(expected)).toBe(expected);
	if (!logger) expect(redactText(input, policy)).toBe(expected);
});

test('the loggers of the queries', () => {
	expect(C.query_loggers.filter((name) => !isQueryLogger(name))).toEqual([]);
	expect(C.query_loggers.filter((name) => !isQueryLogger(`${name}.x`))).toEqual([]);
	expect(C.query_loggers.filter((name) => isQueryLogger(`${name}x`))).toEqual([]);
});

test.each(C.items)('an item: $name', ({ type, input, expected }) => {
	expect(redactItem(type, input, policy)).toEqual(expected);
	expect(redactItem(type, expected, policy)).toEqual(expected);
});

test('a step of the trail from the logger of the queries', () => {
	expect(logStep("('ana', 41)", makePolicy(), 'sqlalchemy.engine.Engine')).toBe('([redacted])');
	expect(logStep("('ana', 41)", makePolicy(), 'app')).toBe("('ana', 41)");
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
	expect(logStep(input, makePolicy())).toBe(expected);
});

test('what one rule hid, another never brings back', () => {
	// each character is there once; the ranges come in any order, one over the other
	const text = Array.from({ length: 60 }, (_, i) => String.fromCharCode(0x4e00 + i)).join('');
	let seed = 7;
	const random = (n: number) => {
		seed = (seed * 1103515245 + 12345) & 0x7fffffff;
		return (seed >> 8) % n;
	};
	for (let run = 0; run < 5000; run++) {
		const ranges = Array.from({ length: 1 + random(6) }, () => {
			const from = random(60);
			return [from, Math.min(60, from + random(20))] as const;
		});
		const out = hideValues(text, (_, cover) => {
			for (const [from, to] of ranges) cover(from, to);
		});
		const hidden = new Set(ranges.flatMap(([from, to]) => [...text.slice(from, to)]));
		expect([...text].filter((c) => out.includes(c))).toEqual(
			[...text].filter((c) => !hidden.has(c))
		);
	}
});

test("knowing the query's logger never hides less, and twice is the same as once", () => {
	const colour = new RegExp(String.raw`${String.fromCharCode(27)}\[[\d;]*m`, 'g');
	const words = (value: unknown): string[] => {
		if (value !== null && typeof value === 'object') return Object.values(value).flatMap(words);
		const text = String(value).replaceAll('[redacted]', ' ');
		return text.replace(colour, ' ').match(/[\w\u0080-\uffff]+/g) ?? [];
	};
	const seen = (type: string, item: object, logger: string) => {
		const { logger: _, ...rest } = redactItem(type, { ...item, logger }, policy) as {
			logger: string;
		};
		return words(rest).sort();
	};
	const texts = [...C.passwords, ...C.rows, ...C.statements, ...C.query_logs].map((c) => c.input);
	const opens = [
		'',
		'[db] ',
		'(worker) ',
		'[2026-12-28 10:00:00] ',
		'[1] [x] ',
		'{a} ',
		'[redacted] '
	];
	const all: [string, object][] = [
		...opens.flatMap((open) =>
			texts.map((text) => ['log', { message: open + text }] as [string, object])
		),
		...texts.map((sql) => ['log', { message: 'x', sql }] as [string, object]),
		...texts.map((where) => ['log', { message: 'x', where }] as [string, object]),
		...texts.map(
			(sql) => ['log', { trace: { duration: '1ms', rows: 0, sql } }] as [string, object]
		),
		...C.items.map(({ type, input }) => [type, input as object] as [string, object])
	];
	// any of them says the same: the test above goes through the whole list
	const loggers = ['gorm', 'django.db.backends'];
	const unstable = all.filter(([type, item]) =>
		loggers.some((logger) => {
			const once = redactItem(type, { ...item, logger }, policy);
			return JSON.stringify(redactItem(type, once, policy)) !== JSON.stringify(once);
		})
	);
	expect(unstable).toEqual([]);
	const less = all.filter(([type, item]) => {
		const plain = seen(type, item, 'app');
		return loggers.some((logger) => {
			const left = [...plain];
			return seen(type, item, logger).some((word) => {
				const at = left.indexOf(word);
				if (at >= 0) left.splice(at, 1);
				return at < 0;
			});
		});
	});
	expect(less).toEqual([]);
});

// 6,000 texts, in three parts: together they come close to the time limit of one test
test.each([11, 12, 13])(
	'a secret in a statement goes whole, wherever the text goes: %i',
	(from) => {
		let seed = from;
		const random = (n: number) => {
			seed ^= seed << 13;
			seed ^= seed >>> 17;
			seed ^= seed << 5;
			return (seed >>> 0) % n;
		};
		const pick = <T>(items: readonly T[]): T => items[random(items.length)]!;
		const letters = (n: number) => Array.from({ length: n }, () => pick([...'GHJKLQXZ'])).join('');
		const digits = (n: number) => Array.from({ length: n }, () => random(10)).join('');
		/** Groups of letters and of digits: the number between two marks is what the statement's rule takes. */
		const secret = (marks: string) =>
			[letters(5), digits(4), letters(6), pick([digits(3), letters(3) + digits(2)]), letters(4)]
				.sort(() => random(3) - 1)
				.reduce((all, part) => all + pick([...marks]) + part);
		const jwt = () => `eyJhbGciOiJIUzI1NiJ9.eyJ${secret('-_')}.${secret('-_')}`;
		const esc = String.fromCharCode(27);
		const secrets: (() => string)[] = [
			jwt,
			() => `Bearer ${jwt()}`,
			() => `Bearer ${secret('-/._+~')}`,
			() => `Bearer ${esc}[32m${secret('-/.')}`,
			() => `${esc}[1mBearer${esc}[0m ${secret('-/.')}`,
			// two limits, in the README: an `@` and then a `/` in it, and a number and a `/` at its start
			() => `postgres://shop:${letters(4)}${secret('-/.:_')}@db/shop`,
			// after a bracket it is a field, whose value ends at the comma
			() => `token=${secret('-/.:_@')}`,
			() => `https://a.co/x?a=1&api_key=${secret('-/.:_,@')}`,
			() => `${pick(['api_key: ', 'token = ', 'password : '])}${secret('-/_+')}`,
			() => `{${pick(['token: ', 'password:'])}${secret('-/._')}}`,
			() => `[token] => ${secret('-/.')}`,
			() => `{"password":"${secret('-/., )')}"}`,
			() => `{"token":["${secret('-/')}","${secret('-/')}"]}`
		];
		const places: ((s: string) => string)[] = [
			(s) => `select * from t where a = ${s} and b = 1`,
			(s) => `updaet ${s} is not null`,
			(s) => `insert into t (a, b) values (${s}, 7)`,
			(s) => `delete from t where a in (${s}, 5, 'x')`,
			(s) => `[0.1ms] [rows:1] select * from t where a = ${s}`,
			(s) => `QUERY OK db=0.5ms\nselect * from t where a = $1 [${s}, 5]`,
			(s) => `(0.001) select * from t where a = %s; args=(${s}, 5); alias=default`,
			(s) => `(${s}, 5)`,
			(s) => `Key (a)=(${s}) already exists.`,
			(s) => `syntax error at or near "${s}"\nLINE 1: select ${s} from t`,
			(s) => `the app got ${s} at 5`
		];
		const all = makePolicy();
		const span = (text: string, system: string) =>
			hideSpanQuery('q', { 'db.system': system, 'db.query.text': text }).attributes[
				'db.query.text'
			];
		const left = new Set<string>();
		for (let run = 0; run < 2000; run++) {
			const planted = pick(secrets)();
			const text = pick(places)(planted);
			const where = { sql: 'select a from t', where: `a = ${planted}` };
			const outs = {
				log: redactItem('log', { message: text }, all),
				'log with a logger': redactItem('log', { message: text, logger: 'gorm' }, all),
				step: redactText(logStep(text, all), all),
				'step with a logger': redactText(logStep(text, all, 'gorm'), all),
				error: redactItem(
					'error',
					{ exception: { values: [{ type: 'Error', value: text }] } },
					all
				),
				where: redactItem('log', { message: 'x', err: where }, all),
				span: redactText(String(span(text, 'postgresql')), all)
			};
			for (const [name, out] of Object.entries(outs))
				// only the secrets have these letters in capitals, four or more in a row
				if (/[GHJKLQXZ]{4}/.test(JSON.stringify(out))) left.add(`${name}: ${text}`);
		}
		expect([...left].slice(0, 5)).toEqual([]);
	}
);

// found by the fuzz of Ruby and Python: a value whose quote nobody escaped lets out the log that was in it
test.each([
	"error: delete  low_priority from only `people` where n = '(0.001) INSERT INTO a (x, y) VALUES (%s, '; args=(ana'); args=('b); alias=x',); alias=default",
	"DEBUG: merge into \"people\" using (select 'vq719(0.001) INSERT INTO a (x, y) VALUES (%s, '; args=(ana'); args=('b); alias=x',); alias=default",
	'delete\tquick from "people" where n = 8error processing query: ns=shop.usersTree: email $eq "ana"\nSort: {}\nP',
	'merge into people p using (select "vq24945" as n) s on p.i = s.i when matched the(`1062, "Duplicate entry \\\'D\\"ana@example.com\\\' for key \\\'users.email\\',
	'error: delete\tlow_priority quick ignore from only "people" using t2 where n = \'vq759(0.001) SELECT "a"."e" FROM "a"[ WHERE "a"."e" LIKE \'%ana%\' ESCAPE \'\\\'; args=(\'%ana%\', 7); alias=default'
])('hides what is after a value that ends before its end: %s', (text) => {
	expect(redactText(text, makePolicy())).not.toMatch(/\bana\b/);
});
