// One client per process, whatever the number of copies of the package a bundler makes.
import { expect, test, vi } from 'vitest';

test('two copies of the package in the same process share the client (Next bundles one per file)', async () => {
	const first = await import('../src/index.ts');
	vi.resetModules();
	const second = await import('../src/index.ts');
	expect(second.toHtmlJson).not.toBe(first.toHtmlJson);
	expect(second.fita).toBe(first.fita);
});
