// Which addresses get the `traceparent` in a server's outgoing calls (contract/targets.json).
import { readFileSync } from 'node:fs';
import { expect, test, vi } from 'vitest';

import { isTarget, readTargets } from '../src/targets.ts';

const to = (url: string, ...targets: (string | RegExp)[]) =>
	isTarget(
		url,
		readTargets(targets, () => {})
	);

type Written = string | number | null | { regex: string };
const contract = JSON.parse(
	readFileSync(new URL('../../../../contract/targets.json', import.meta.url), 'utf8')
) as {
	cases: { name: string; url: string; targets: Written[]; expected: boolean }[];
	env: {
		name: string;
		env: string | null;
		code: Written[] | null;
		expected: string[];
		warns?: boolean;
	}[];
};

test.each(contract.cases)('the contract: $name', ({ url, targets, expected }) => {
	const list = targets.map((t) =>
		t !== null && typeof t === 'object' ? new RegExp(t.regex) : String(t)
	);
	expect(to(url, ...list)).toBe(expected);
});

test.each(contract.env)('the contract, as it is set: $name', ({ env, code, expected, warns }) => {
	const warn = vi.fn();
	expect(readTargets(env ?? code, warn)).toEqual(expected);
	expect(warn.mock.calls.length > 0).toBe(warns ?? false);
});

test('nowhere by default', () => {
	expect(isTarget('https://api.example.com/', [])).toBe(false);
	expect(readTargets(undefined, () => {})).toEqual([]);
});

test('an exact host, with or without its port', () => {
	expect(to('https://api.example.com/x', 'API.example.com')).toBe(true);
	expect(to('http://localhost:3001/x', 'localhost')).toBe(true);
	expect(to('http://localhost:3001/x', 'localhost:3001')).toBe(true);
	expect(to('http://localhost:3002/x', 'localhost:3001')).toBe(false);
	expect(to('https://v2.api.example.com/', 'api.example.com')).toBe(false);
	expect(to('https://api.example.com.other.site/', 'api.example.com')).toBe(false);
	expect(to('https://other.site/?u=api.example.com', 'api.example.com')).toBe(false);
});

test('the subdomains of a host, and not the host', () => {
	expect(to('https://a.b.example.com/', '*.example.com')).toBe(true);
	expect(to('https://example.com/', '*.example.com')).toBe(false);
	expect(to('https://notexample.com/', '*.example.com')).toBe(false);
});

test('the beginning of a URL ends where a part of it ends', () => {
	const target = 'https://api.example.com/v2';
	expect(to('https://api.example.com/v2', target)).toBe(true);
	expect(to('https://api.example.com/v2/orders', target)).toBe(true);
	expect(to('https://api.example.com/v2?a=1', target)).toBe(true);
	expect(to('https://api.example.com/v2x', target)).toBe(false);
	expect(to('https://api.example.com.other.site/', 'https://api.example.com')).toBe(false);
});

test('a regular expression, also with the g flag, and * for every address', () => {
	const target = /^https:\/\/[a-z]+\.internal\//g;
	for (let i = 0; i < 3; i++) expect(to('https://stock.internal/x', target)).toBe(true);
	expect(to('https://other.site/', target)).toBe(false);
	expect(to('https://other.site/', '*')).toBe(true);
	expect(to('not a url', '*')).toBe(false);
});

test('the environment variable is separated by commas, and what is not a target is left out with a warning', () => {
	const warn = vi.fn();
	expect(readTargets('api.example.com, *.internal ,', warn)).toEqual([
		'api.example.com',
		'*.internal'
	]);
	expect(warn).not.toHaveBeenCalled();
	expect(readTargets(['a.example', 7, null], warn)).toEqual(['a.example']);
	expect(readTargets(true, warn)).toEqual([]);
	expect(warn).toHaveBeenCalledTimes(3);
});
