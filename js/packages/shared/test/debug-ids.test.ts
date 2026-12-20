import { afterEach, describe, expect, test, vi } from 'vitest';

import { withDebugIds } from '../src/debug-ids.ts';
import { makePolicy } from '../src/redact.ts';

const A = '11111111-aaaa-4aaa-8aaa-111111111111';
const B = '22222222-bbbb-4bbb-8bbb-222222222222';
const policy = makePolicy();

/** What the snippet the bundler plugin puts at the start of each file does. */
function inject(stack: string, id: unknown): void {
	const g = globalThis as { _sentryDebugIds?: Record<string, unknown> };
	(g._sentryDebugIds ??= {})[stack] = id;
}
const v8 = (file: string) => `Error\n    at ${file}:1:350\n    at ${file}:1:500`;
const event = (...files: string[]) => ({
	exception: {
		values: [
			{
				stacktrace: {
					frames: files.map((f) => ({ filename: f, ...(f[0] === '/' ? { abs_path: f } : {}) }))
				}
			}
		]
	}
});
const image = (code_file: string, debug_id: string) => ({
	type: 'sourcemap',
	code_file,
	debug_id
});

afterEach(() => vi.unstubAllGlobals());

describe("the bundler's debug ids", () => {
	test('each file in the stack carries its id, only once, with the same text as the frame', () => {
		vi.stubGlobal('_sentryDebugIds', undefined);
		inject(v8('https://shop.example/assets/app.js'), A);
		// Node writes file://, which the error's stack doesn't carry
		inject(v8('file:///srv/shop/dist/server.js'), B);
		inject(v8('https://shop.example/assets/other.js'), A);
		const e = event(
			'https://shop.example/assets/app.js',
			'/srv/shop/dist/server.js',
			'https://shop.example/assets/app.js',
			'https://third-party.example/x.js'
		);
		expect(withDebugIds(e, policy)).toEqual({
			...e,
			debug_meta: {
				images: [
					image('https://shop.example/assets/app.js', A),
					image('/srv/shop/dist/server.js', B)
				]
			}
		});
	});

	test('the Firefox and Safari stack works as a key too', () => {
		vi.stubGlobal('_sentryDebugIds', undefined);
		inject('@https://shop.example/app.js:1:350\n@https://shop.example/app.js:1:500\n', A);
		expect(withDebugIds(event('https://shop.example/app.js'), policy)).toMatchObject({
			debug_meta: { images: [image('https://shop.example/app.js', A)] }
		});
	});

	test('a file brought in later by import() is included', () => {
		vi.stubGlobal('_sentryDebugIds', undefined);
		inject(v8('https://shop.example/a.js'), A);
		expect(withDebugIds(event('https://shop.example/b.js'), policy)).not.toHaveProperty(
			'debug_meta'
		);
		inject(v8('https://shop.example/b.js'), B);
		expect(withDebugIds(event('https://shop.example/b.js'), policy)).toMatchObject({
			debug_meta: { images: [image('https://shop.example/b.js', B)] }
		});
	});

	test('an address with a secret stays hidden, and still finds the id', () => {
		vi.stubGlobal('_sentryDebugIds', undefined);
		inject(v8('https://shop.example/app.js?token=must-not-leak'), A);
		// the event gets here already redacted
		const clean = 'https://shop.example/app.js?token=[redacted]';
		const out = withDebugIds(event(clean), policy);
		expect(out).toMatchObject({ debug_meta: { images: [image(clean, A)] } });
		expect(JSON.stringify(out)).not.toContain('must-not-leak');
	});

	test('without the map, without a known file or with garbage in its place, nothing changes', () => {
		const e = event('https://shop.example/app.js');
		for (const ids of [undefined, null, 7, 'x', [], {}]) {
			vi.stubGlobal('_sentryDebugIds', ids);
			expect(withDebugIds(e, policy)).toBe(e);
		}
		vi.stubGlobal('_sentryDebugIds', {
			'no stack': A,
			[v8('https://shop.example/app.js')]: "the customer's password"
		});
		expect(withDebugIds(e, policy)).toBe(e);
		vi.stubGlobal('_sentryDebugIds', { [v8('https://shop.example/app.js')]: A });
		for (const odd of [{}, { exception: null }, { exception: { values: [null, {}, 7] } }])
			expect(withDebugIds(odd, policy)).toBe(odd);
	});
});
