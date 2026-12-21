// The routine nobody is behind (contract/routine.json): the paths that become neither a trace nor a request metric,
// and how the app's list and FITA_TRACE_ROUTINE come in.
import { readFileSync } from 'node:fs';
import { describe, expect, test } from 'vitest';

import {
	DEFAULT_IGNORED_PATHS,
	ignoredPaths,
	isIgnoredPath,
	readPathList
} from '../../shared/src/routine.ts';
import { readConfig } from '../src/config.ts';

type Case = { path: string; extra: string[]; routine?: boolean; expected: boolean; note: string };
const contract = JSON.parse(
	readFileSync(new URL('../../../../contract/routine.json', import.meta.url), 'utf8')
) as {
	default_paths: string[];
	cases: Case[];
	env: { value: string; expected: string[]; note: string }[];
};

describe('contract/routine.json', () => {
	test('the default list', () => {
		expect(DEFAULT_IGNORED_PATHS).toEqual(contract.default_paths);
	});

	for (const c of contract.cases)
		test(`${c.path}: ${c.note}`, () => {
			expect(isIgnoredPath(c.path, ignoredPaths(c.extra, c.routine === true))).toBe(c.expected);
		});

	for (const c of contract.env)
		test(`FITA_IGNORE_PATHS: ${c.note}`, () => {
			expect(readPathList(c.value)).toEqual(c.expected);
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

	test('the option and the variable add to the default list', () => {
		const c = read({ ignorePaths: ['/saude'] }, { FITA_IGNORE_PATHS: '/ping' });
		expect(c.ignorePaths).toEqual([...contract.default_paths, '/saude', '/ping']);
	});

	test('FITA_TRACE_ROUTINE=true (or 1) empties the list, over the code', () => {
		expect(read({ ignorePaths: ['/saude'] }, { FITA_TRACE_ROUTINE: 'true' }).ignorePaths).toEqual(
			[]
		);
		expect(read({}, { FITA_TRACE_ROUTINE: '1' }).ignorePaths).toEqual([]);
		expect(read({ traceRoutine: true }).ignorePaths).toEqual([]);
		expect(read({ traceRoutine: true }, { FITA_TRACE_ROUTINE: 'false' }).ignorePaths).toEqual(
			contract.default_paths
		);
	});

	test('a list that is not a list of text is left out, and the default stays', () => {
		expect(read({ ignorePaths: '/saude' }).ignorePaths).toEqual(contract.default_paths);
		expect(read({ ignorePaths: [1, '/saude'] }).ignorePaths).toEqual([
			...contract.default_paths,
			'/saude'
		]);
	});
});
