import { describe, expect, test } from 'vitest';

import { attempt, isError, messageOf, readFields, UNREADABLE } from '../src/safe.ts';

const boom = (): never => {
	throw new Error('unreadable');
};
/** A `Proxy` that throws on any read, even in `instanceof`. */
const dead = () => {
	const { proxy, revoke } = Proxy.revocable({}, {});
	revoke();
	return proxy;
};

describe('reading what belongs to the app', () => {
	test('what throws becomes the fallback value', () => {
		expect(attempt(() => 1, 2)).toBe(1);
		expect(attempt(boom, 2)).toBe(2);
	});

	test('isError answers even for what cannot be asked', () => {
		expect(isError(new TypeError('x'))).toBe(true);
		expect(isError({ message: 'x' })).toBe(false);
		expect(isError(dead())).toBe(false);
	});

	test("messageOf: the error's message, the text of anything else, and never an error", () => {
		expect(messageOf(new Error('gateway down'))).toBe('gateway down');
		expect(messageOf('just text')).toBe('just text');
		expect(messageOf(Object.create(null))).toBe(UNREADABLE);
		expect(messageOf(Object.defineProperty(new Error(), 'message', { get: boom }))).toBe(
			UNREADABLE
		);
	});

	test('readFields: only the field that cannot be read is lost', () => {
		const fields = Object.defineProperty({ order: 7, total: 10 }, 'customer', {
			enumerable: true,
			get: boom
		});
		expect(readFields(fields)).toEqual({ order: 7, total: 10, customer: UNREADABLE });
		expect(readFields({ a: 1 })).toEqual({ a: 1 });
		expect(readFields(dead())).toEqual({});
	});
});
