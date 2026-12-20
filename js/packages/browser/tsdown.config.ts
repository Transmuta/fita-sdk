import { defineConfig } from 'tsdown';

// A single file, with the common code (`../shared`) inside: the site gets zero dependencies. Not minified
// in the package: the site's bundler minifies, and whoever audits it can read what will run.
export default defineConfig({
	entry: ['src/index.ts'],
	format: 'esm',
	platform: 'browser',
	target: 'es2020',
	dts: true,
	clean: true,
	minify: false,
	sourcemap: false,
	fixedExtension: false,
	hash: false
});
