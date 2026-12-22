// Where to record, by the contract (`contract/browser.json`, `replay_pages`): the same rule Fita applies at the door.
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { describe, expect, it } from 'vitest';

import { readSettings } from '../../browser/src/settings.ts';
import { matches, pagesOf, recorded } from '../src/pages.ts';

type Contract = {
	replay_pages: {
		matching: { pattern: string; path: string; matches: boolean }[];
		choosing: {
			note: string;
			answer: Record<string, unknown> | null;
			code: { pages?: string[]; ignorePages?: string[] };
			recorded: Record<string, boolean>;
		}[];
	};
};

const CONTRACT = JSON.parse(
	readFileSync(join(import.meta.dirname, '../../../../contract/browser.json'), 'utf8')
) as Contract;

describe('contract: where to record', () => {
	it.each(CONTRACT.replay_pages.matching)(
		'$pattern against $path: $matches',
		({ pattern, path, matches: expected }) => {
			expect(matches(pattern, path)).toBe(expected);
		}
	);

	it.each(CONTRACT.replay_pages.choosing)('$note', ({ answer, code, recorded: expected }) => {
		const settings = answer === null ? undefined : readSettings({ replay: answer }).replay;
		const pages = pagesOf(code, settings);
		const got = Object.fromEntries(
			Object.keys(expected).map((path) => [path, recorded(path, pages)])
		);
		expect(got).toEqual(expected);
	});
});

describe('a pattern full of stars', () => {
	// The pattern comes from Fita's settings: as a regular expression, `/*/*/*…/Z` took seconds and froze the
	// visitor's tab. The comparison keeps one way back, so it never takes more than path × pattern steps.
	it('answers at once, however many stars it has', () => {
		const pattern = `${'/*'.repeat(60)}/Z`;
		const path = `/${'a/'.repeat(100)}b`;
		const start = performance.now();
		expect(matches(pattern, path)).toBe(false);
		expect(matches('*o*o*o*o*o*o*o*o*o*o*o*o*X', '/' + 'o'.repeat(40))).toBe(false);
		expect(performance.now() - start).toBeLessThan(50);
	});

	it.each([
		['/a/*/c/*', '/a/b/c/d', true],
		['/a/*/c/*', '/a/b/c', false],
		['*', '/', true],
		['/**', '/x/y', true],
		['/a*b*c', '/aXbYc', true],
		['/a*b*c', '/aXbYcZ', false],
		['/a*a', '/a', false],
		['/a*a', '/aa', true],
		['/*.html', '/x.html', true],
		['/*.html', '/xahtml', false]
	])('%s against %s: %s', (pattern, path, expected) => {
		expect(matches(pattern, path)).toBe(expected);
	});
});
