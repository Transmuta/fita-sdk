// @vitest-environment happy-dom
// The file the site loads: it runs by itself when read, and nothing that goes wrong in it reaches the site.
import { afterEach, beforeEach, expect, it, vi } from 'vitest';

let warn: ReturnType<typeof vi.spyOn>;
beforeEach(() => {
	vi.resetModules();
	warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
});
afterEach(() => {
	vi.doUnmock('../src/tag.ts');
	warn.mockRestore();
	document.head.innerHTML = '';
});

it('without document.currentScript, finds its own tag by the address and data-key', async () => {
	const start = vi.fn();
	vi.doMock('../src/tag.ts', () => ({ start }));
	document.head.innerHTML =
		'<script type="text/plain" src="https://fita.sh/v1.js" data-key="fita_br_pub_abc"></script>';
	await import('../src/index.ts');
	expect(start).toHaveBeenCalledWith(document.querySelector('script'));
});

it('an error when turning on becomes a console warning, and the site carries on', async () => {
	const error = new Error('defect');
	vi.doMock('../src/tag.ts', () => ({
		start: () => {
			throw error;
		}
	}));
	await import('../src/index.ts');
	expect(warn).toHaveBeenCalledWith('[fita]', 'the Fita script stopped.', error);
});
