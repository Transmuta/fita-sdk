// The files the server hands out as they are (contract/static-assets.json): a GET to a script, a style, a font, an
// image or a framework's build becomes neither a trace nor a request metric, as @sentry/node's `ignoreStaticAssets`.
import { readFileSync } from 'node:fs';
import { describe, expect, test } from 'vitest';

import { isStaticAsset, readStaticSwitch } from '../../shared/src/routine.ts';
import { readConfig } from '../src/config.ts';

type Case = {
	method: string;
	path: string;
	ignore_static_assets?: boolean;
	expected: boolean;
	note: string;
};
const contract = JSON.parse(
	readFileSync(new URL('../../../../contract/static-assets.json', import.meta.url), 'utf8')
) as { cases: Case[]; env: { value: string; expected: boolean | null; note: string }[] };

describe('contract/static-assets.json', () => {
	for (const c of contract.cases)
		test(`${c.method} ${c.path}: ${c.note}`, () => {
			const on = c.ignore_static_assets !== false;
			expect(on && isStaticAsset(c.method, c.path)).toBe(c.expected);
		});

	for (const c of contract.env)
		test(`FITA_IGNORE_STATIC_ASSETS: ${c.note}`, () => {
			expect(readStaticSwitch(c.value) ?? null).toBe(c.expected);
		});

	test("what isn't a method and a path is no static file", () => {
		expect(isStaticAsset(undefined, '/a.js')).toBe(false);
		expect(isStaticAsset('GET', 42)).toBe(false);
	});
});

describe('in the configuration', () => {
	const KEY = 'fita_br_sec_test1234567890';
	const read = (o: Record<string, unknown>, env: Record<string, string> = {}) => {
		const before = { ...process.env };
		for (const name of Object.keys(process.env))
			if (name.startsWith('FITA_')) delete process.env[name];
		Object.assign(process.env, env);
		try {
			return readConfig({ key: KEY, ...o }, () => {})!;
		} finally {
			process.env = before;
		}
	};

	test('on by default; `ignoreStaticAssets: false` keeps them, and the variable wins over the code', () => {
		expect(read({}).ignoreStaticAssets).toBe(true);
		expect(read({ ignoreStaticAssets: false }).ignoreStaticAssets).toBe(false);
		expect(read({}, { FITA_IGNORE_STATIC_ASSETS: 'false' }).ignoreStaticAssets).toBe(false);
		expect(
			read({ ignoreStaticAssets: false }, { FITA_IGNORE_STATIC_ASSETS: 'true' }).ignoreStaticAssets
		).toBe(true);
	});
});
