import { defineConfig } from 'tsdown';

// One file per entry, with the common code (`../shared`) inside: whoever installs it gets zero dependencies. No
// minifying: the published code has to be readable by whoever audits it.
export default defineConfig({
	entry: ['src/index.ts', 'src/register.ts'],
	format: 'esm',
	platform: 'node',
	target: 'node22',
	dts: true,
	clean: true,
	minify: false,
	sourcemap: false,
	fixedExtension: false,
	hash: false
});
