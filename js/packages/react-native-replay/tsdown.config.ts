import { defineConfig } from 'tsdown';

// One file, as in ../react-native: not minified, because the app's Metro minifies, and whoever audits it can read what
// will run.
export default defineConfig({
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
});
