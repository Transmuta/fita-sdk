import { describe, expect, test } from 'vitest';

import { httpAnswer, svelteKitFailure, unwrapHttp } from '../src/frameworks.ts';

describe("SvelteKit's error", () => {
	test('in SvelteKit 3, only the unknown kind is a failure', () => {
		expect(svelteKitFailure({ kind: 'unknown', status: 500 })).toBe(true);
		for (const kind of ['app', 'framework', 'validation'])
			expect(svelteKitFailure({ kind, status: 500 })).toBe(false);
	});

	test('in SvelteKit 2, a status of 500 or above, or none', () => {
		expect(svelteKitFailure({ status: 500 })).toBe(true);
		expect(svelteKitFailure({ status: 503 })).toBe(true);
		expect(svelteKitFailure({})).toBe(true);
		expect(svelteKitFailure({ status: 404 })).toBe(false);
	});

	test('nothing to read is not a failure; a kind that throws is read as none, as SvelteKit 2 with no status', () => {
		expect(svelteKitFailure(undefined)).toBe(false);
		expect(
			svelteKitFailure(
				Object.defineProperty({}, 'kind', {
					get() {
						throw new Error('x');
					}
				})
			)
		).toBe(true);
	});
});

describe("h3's (Nitro, Nuxt) error", () => {
	test('a 3xx or 4xx the app threw on purpose is an answer', () => {
		expect(httpAnswer({ statusCode: 404, unhandled: false })).toBe(true);
		expect(httpAnswer({ statusCode: 302 })).toBe(true);
		// h3 2 says `status`
		expect(httpAnswer({ status: 401 })).toBe(true);
	});

	test('a 500, an error h3 wrapped (unhandled), or an error with no status is a failure', () => {
		expect(httpAnswer({ statusCode: 500 })).toBe(false);
		expect(httpAnswer({ statusCode: 400, unhandled: true })).toBe(false);
		expect(httpAnswer(new Error('x'))).toBe(false);
		expect(httpAnswer('x')).toBe(false);
		expect(httpAnswer(null)).toBe(false);
		expect(httpAnswer({ statusCode: '404' })).toBe(false);
	});

	test('the error h3 wrapped is sent as the app threw it; any other, as it is', () => {
		const cause = new TypeError('broke');
		expect(unwrapHttp({ unhandled: true, cause })).toBe(cause);
		const plain = new Error('broke', { cause });
		expect(unwrapHttp(plain)).toBe(plain);
		// Nuxt's showError(error): not marked, but made from it, with its message
		expect(unwrapHttp({ statusCode: 500, message: 'broke', cause })).toBe(cause);
		const other = { statusCode: 500, message: 'Gateway', cause };
		expect(unwrapHttp(other)).toBe(other);
		const empty = { unhandled: true, cause: undefined };
		expect(unwrapHttp(empty)).toBe(empty);
		expect(unwrapHttp('x')).toBe('x');
	});
});
