// The package bundles rrweb: everything in the final file that comes from elsewhere has to be checked and have its
// license notice in LICENSE. An update that brings new code in fails here.
import { readFileSync } from 'node:fs';
import { describe, expect, it } from 'vitest';

const bundle = readFileSync(new URL('../dist/index.js', import.meta.url), 'utf8');
const license = readFileSync(new URL('../LICENSE', import.meta.url), 'utf8');

describe('what is bundled', () => {
	it('from outside, only the rrweb recorder, at the checked version', () => {
		const origins = new Set(
			[...bundle.matchAll(/^\/\/ (.+)$/gm)]
				.map((m) => m[1]!)
				.filter((path) => !/^(src|\.\.\/shared\/src)\//.test(path))
		);
		expect([...origins]).toEqual([
			'../../node_modules/.pnpm/@rrweb+record@2.3.1/node_modules/@rrweb/record/dist/record.js'
		]);
	});

	it('LICENSE carries the notice of every bundled author', () => {
		expect(license).toContain(
			'Contributors (https://github.com/rrweb-io/rrweb/graphs/contributors)'
		);
		expect(license).toContain('Copyright (c) 2012 Niklas von Hertzen');
		// base64-arraybuffer is the only third-party code the recorder carries inside it
		expect(bundle).toContain('node_modules/base64-arraybuffer/');
	});

	it('the package imports nothing from outside', () => {
		expect(bundle).not.toMatch(/^import .* from ["'](?!\.)/m);
	});
});
