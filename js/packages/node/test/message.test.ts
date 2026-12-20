// The message that came from an object: the text is Node's, without the value of the fields with a secret name.
import { format } from 'node:util';
import { describe, expect, test } from 'vitest';

import { makePolicy } from '../../shared/src/redact.ts';
import { messageText } from '../src/message.ts';

const policy = makePolicy();
const text = (...args: unknown[]) => messageText(args, policy);

describe('what has no secret goes out as Node writes it', () => {
	class Order {
		id = 7;
		items = ['mug', 't-shirt'];
	}
	const token = new Error('invalid token');
	token.stack = 'Error: invalid token\n    at readToken (/app/auth-token.ts:12:5)';
	test.each([
		['text only', ['token: 123 and password: "x"']],
		['with a format', ['order %d from %s: %j', 7, 'Ana', { total: 10 }]],
		['objects', [{ a: 1, b: [1, 2, { c: null }] }, new Map([['a', 1]]), new Order()]],
		['an error, with the stack of a file called token', ['failed', token]],
		['a secret name without a value', [{ password: undefined, token: null }]],
		['the error class is not a field', [Object.assign(new Error(), { stack: 'TokenError: 3 x' })]]
	])('%s', (_name, args) => {
		expect(text(...args)).toBe(format(...args));
	});
});

describe('the value of a field with a secret name does not go', () => {
	const secret = 'abc123';
	const circular: Record<string, unknown> = { name: 'a', password: secret };
	circular['me'] = circular;
	class Account {
		readonly #password = secret;
		[Symbol.for('nodejs.util.inspect.custom')]() {
			return `Account { password: '${this.#password}' }`;
		}
	}
	test.each<[string, unknown[]]>([
		['an object in place of the message', [{ order: 7, password: secret }]],
		['after the text', ['signed in', { 'x-api-key': secret }]],
		['inside a list and an object', [[{ account: { access_token: secret } }]]],
		['the value is an object', [{ credentials: { user: secret, pass: [secret] }, x: 1 }]],
		['the value is a number', [{ cvv: 123, end: secret.length }]],
		['the value has quotes and braces', [{ password: `'"}${secret}{[`, x: 1 }]],
		['the value has several lines', [{ password: `${'line\n'.repeat(30)}${secret}` }]],
		['Map', [new Map([['token', secret]])]],
		['the value belongs to a class', [{ token: new Map([['a', secret]]), x: 1 }]],
		['the value is a Buffer', [{ secret: Buffer.from('abc123') }]],
		['symbol', [{ [Symbol('kToken')]: secret }]],
		['%j', ['%j', { a: { password: secret } }]],
		['%o', ['%o', { a: { password: secret } }]],
		['cycle', [circular]],
		['Headers', [new Headers({ cookie: secret })]],
		['URLSearchParams', [new URLSearchParams({ token: secret })]],
		['a class that writes what it hides', [new Account()]],
		[
			'an error with the response attached',
			[Object.assign(new Error('x'), { config: { password: secret } })]
		],
		['JSON in a text of the object', [{ data: JSON.stringify({ password: secret }) }]]
	])('%s', (_name, args) => {
		const before = format(...args);
		const got = text(...args);
		expect(before).toMatch(/abc123|61 62 63|cvv: 123/);
		expect(got).not.toMatch(/abc123|61 62 63|cvv: 123/);
		expect(got).toContain('[redacted]');
	});

	test('the rest of the text stays', () => {
		expect(text('signed in', { order: 7, password: 'x', shop: 'downtown' })).toBe(
			"signed in { order: 7, password: '[redacted]', shop: 'downtown' }"
		);
	});

	test('the extra fields and the ones released by the redact option apply here too', () => {
		const custom = makePolicy({ fields: ['enrollment'], allow: ['cpf'] });
		expect(messageText([{ enrollment: 'm1', cpf: 'c1' }], custom)).toBe(
			"{ enrollment: '[redacted]', cpf: 'c1' }"
		);
	});
});

test('an object that throws when written is lost, and the rest of the line stays', () => {
	const evil = {
		[Symbol.for('nodejs.util.inspect.custom')]() {
			throw new Error('unreadable');
		}
	};
	expect(text('charging', evil, { order: 7 })).toBe('charging [unreadable] { order: 7 }');
});

// a huge line in the console can't stop the app: each of these texts would make a backtracking search take seconds
test.each([
	['colons', ': '],
	['secrets without a value', 'token: '],
	['secrets opened and not closed', 'token: [ '],
	['open quotes', "token: '"],
	['closers', ']) '],
	['spaces', ' '],
	['letters', 'a'],
	['numbers', '1']
])('the time is linear in the size of the text: %s', (_name, piece) => {
	const big = {
		inspected: 1,
		[Symbol.for('nodejs.util.inspect.custom')]: () => piece.repeat(60_000)
	};
	const started = performance.now();
	text(big);
	expect(performance.now() - started).toBeLessThan(1000);
});
