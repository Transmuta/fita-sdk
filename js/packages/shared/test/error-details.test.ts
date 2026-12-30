// What an error says besides its message (contract/error_details.json): the errors inside it, its code and its cause.
import { readFileSync } from 'node:fs';
import { describe, expect, test } from 'vitest';

import { errorDetails, plainError } from '../src/error-details.ts';
import { exceptionValues } from '../src/errors.ts';
import { makePolicy, redact } from '../src/redact.ts';

const refused = (address: string) =>
	Object.assign(new Error(`connect ECONNREFUSED ${address}`), { code: 'ECONNREFUSED' });
const texts = (error: unknown) => exceptionValues(error).map((v) => `${v.type}: ${v.value}`);

const contract = JSON.parse(
	readFileSync(new URL('../../../../contract/error_details.json', import.meta.url), 'utf8')
) as {
	nothing: string;
	cases: { name: string; chain: Record<string, unknown>[]; expected: Record<string, unknown> }[];
	groups: { name: string; errors: string[]; message: string; expected: string[] }[];
};

describe('the contract', () => {
	test.each(contract.cases)('$name', ({ chain, expected }) => {
		const error = chain.reduceRight<Error | undefined>(
			(cause, own) => Object.assign(new Error('x', { cause }), own),
			undefined
		);
		const got = Object.entries(errorDetails(error)).map(([k, v]) => [`error.${k}`, v]);
		expect(Object.fromEntries(got)).toEqual(expected);
	});

	test.each(contract.groups)('$name', ({ errors, message, expected }) => {
		const group = new AggregateError(
			errors.map((e) => new Error(e)),
			message
		);
		expect(exceptionValues(group).map((v) => v.value)).toEqual(expected);
	});

	test('capturing nothing says so', () => {
		expect(exceptionValues(null)[0]).toMatchObject({ type: 'Error' });
		expect(exceptionValues(null)[0]!.value).toContain(contract.nothing);
	});
});

describe('the error event', () => {
	test('the errors inside an AggregateError go before it, and give it the message Node leaves empty', () => {
		const error = new AggregateError([refused('::1:5432'), refused('127.0.0.1:5432')]);
		expect(texts(error)).toEqual([
			'Error: connect ECONNREFUSED 127.0.0.1:5432',
			'Error: connect ECONNREFUSED ::1:5432',
			'AggregateError: connect ECONNREFUSED ::1:5432; connect ECONNREFUSED 127.0.0.1:5432'
		]);
	});

	test('as the cause of another, too; the message it has stays', () => {
		const error = new TypeError('fetch failed', {
			cause: new AggregateError([refused('a'), 'text'], 'all failed')
		});
		expect(texts(error)).toEqual([
			'Error: text',
			'Error: connect ECONNREFUSED a',
			'AggregateError: all failed',
			'TypeError: fetch failed'
		]);
	});

	test('one that contains itself, or thousands, ends', () => {
		const loop = new AggregateError([], 'loop');
		loop.errors.push(loop, ...Array.from({ length: 5000 }, (_, i) => new Error(String(i))));
		loop.cause = loop;
		const values = texts(loop);
		expect(values.length).toBeLessThanOrEqual(10);
		expect(values.at(-1)).toBe('AggregateError: loop');
	});

	test('without an error, it says so instead of going blank', () => {
		expect(texts(undefined)).toEqual(['Error: No error was given (undefined)']);
		expect(texts(null)).toEqual(['Error: No error was given (null)']);
	});
});

describe('the details', () => {
	test("the driver's code and names go; the row's values and the request don't", () => {
		const error = Object.assign(new Error('duplicate key'), {
			code: '23505',
			constraint: 'users_email_key',
			table: 'users',
			detail: 'Key (email)=(ana@example.com) already exists.',
			sql: "insert into users values ('ana@example.com')",
			config: { headers: { authorization: 'Bearer x' } }
		});
		expect(errorDetails(error)).toEqual({
			code: '23505',
			constraint: 'users_email_key',
			table: 'users'
		});
	});

	test('of what caused it, when the error itself has none; the closest wins', () => {
		const cause = Object.assign(new Error('pg'), { code: '23505', table: 'users' });
		const error = Object.assign(new Error('query failed', { cause }), { code: 'E_QUERY' });
		expect(errorDetails(error)).toEqual({ code: 'E_QUERY', table: 'users' });
		expect(errorDetails(new AggregateError([refused('a')]))).toEqual({ code: 'ECONNREFUSED' });
	});

	test('what is not an error, or breaks when read, has none', () => {
		expect(errorDetails('text')).toEqual({});
		expect(errorDetails(undefined)).toEqual({});
		const broken = Object.defineProperty(new Error('x'), 'code', {
			get: () => {
				throw new Error('getter');
			}
		});
		expect(errorDetails(broken)).toEqual({});
	});
});

test("an error in a log's field keeps its cause, with the secrets in it hidden", () => {
	const cause = Object.assign(new Error('refused'), { code: 'ECONNREFUSED' });
	const err = new Error('payment failed', { cause });
	expect(redact({ err }, makePolicy())).toMatchObject({
		err: {
			name: 'Error',
			message: 'payment failed',
			cause: { message: 'refused', code: 'ECONNREFUSED' }
		}
	});
	const odd = new Error('odd', { cause: { password: 'must-not-leak' } });
	expect(JSON.stringify(redact({ odd }, makePolicy()))).not.toContain('must-not-leak');
	const loop = new Error('loop');
	loop.cause = loop;
	expect(JSON.stringify(redact({ loop }, makePolicy()))).toContain('[circular]');
	expect(plainError(new Error('alone'))).not.toHaveProperty('cause');
});
