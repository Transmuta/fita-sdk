import { describe, expect, test } from 'vitest';

import { svelteKitFailure } from '../src/frameworks.ts';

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
