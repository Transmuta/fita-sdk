import { defineConfig } from 'tsdown';

// Two files, each with the common code (`../shared`) inside: the app gets zero dependencies. Not minified:
// the app's Metro minifies, and whoever audits it can read what will run.
export default defineConfig([
	{
		// what goes in the app. `react-native` belongs to the app (peer dependency) and stays out. Hermes runs
		// ES2019 without translation, and Metro translates the rest
		entry: ['src/index.ts'],
		deps: { neverBundle: ['react-native'] },
		format: 'esm',
		platform: 'neutral',
		target: 'es2019',
		dts: true,
		clean: true,
		minify: false,
		sourcemap: false,
		fixedExtension: false,
		hash: false
	},
	{
		// the source map upload, which runs in the build, on Node
		entry: ['src/symbols.ts'],
		format: 'esm',
		platform: 'node',
		target: 'node20',
		dts: false,
		clean: false,
		minify: false,
		sourcemap: false,
		fixedExtension: false,
		hash: false
	}
]);
