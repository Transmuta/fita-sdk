import { defineConfig } from 'tsdown';

// A single file, with the common code (`../shared`) and rrweb inside: the site gets zero dependencies, and
// the rrweb it gets is exactly the one we checked (its parts depend on each other by version range, and
// would change without us knowing). The license notices of what goes in are in LICENSE
// (test/license.test.ts checks them). Not minified in the package: the site's bundler minifies, and whoever
// audits it can read what will run.
export default defineConfig({
	entry: ['src/index.ts'],
	format: 'esm',
	platform: 'browser',
	// ES2022: rrweb's class fields go as they are, without a helper injected by the bundler
	target: 'es2022',
	dts: true,
	clean: true,
	minify: false,
	sourcemap: false,
	fixedExtension: false,
	hash: false,
	noExternal: [
		/^@rrweb\//,
		/^rrweb/,
		/^rrdom/,
		'base64-arraybuffer',
		'mitt',
		'nanoid',
		'postcss',
		'picocolors',
		'source-map-js',
		'@xstate/fsm'
	]
});
