// `/v1.js` embeds rrweb (through @fita-sh/browser-replay): everything that enters the file from another origin has to
// be checked and have its license notice in the LICENSE, which goes at the start of the file.
import { readFileSync } from 'node:fs';
import { describe, expect, it } from 'vitest';

const readable = readFileSync(new URL('../dist/v1.readable.js', import.meta.url), 'utf8');
const served = readFileSync(new URL('../dist/v1.js', import.meta.url), 'utf8');
const license = readFileSync(new URL('../LICENSE', import.meta.url), 'utf8');

describe('the /v1.js', () => {
	it("from outside Fita's packages, only rrweb's recorder, at the checked version", () => {
		const origins = new Set(
			[...readable.matchAll(/^\/\/ (.+)$/gm)]
				.map((m) => m[1]!)
				.filter((path) => !/^(src|\.\.\/(browser|browser-replay|shared)\/src)\//.test(path))
		);
		expect([...origins]).toEqual([
			'../../node_modules/.pnpm/@rrweb+record@2.3.1/node_modules/@rrweb/record/dist/record.js'
		]);
	});

	it('the served file starts with the whole LICENSE, with the notice of each embedded author', () => {
		expect(license).toContain(
			'Contributors (https://github.com/rrweb-io/rrweb/graphs/contributors)'
		);
		expect(license).toContain('Copyright (c) 2012 Niklas von Hertzen');
		expect(served.startsWith(`/*!\n${license}`)).toBe(true);
	});

	it('it is a plain script, with no import or export, that leaves nothing loose on window besides Fita', () => {
		for (const file of [readable, served]) {
			expect(file).not.toMatch(/^\s*(import|export)\s/m);
		}
		expect(served.slice(served.indexOf('*/') + 2).trimStart()).toMatch(
			/^\(function|^\(\(\)|^!function/
		);
	});
});
