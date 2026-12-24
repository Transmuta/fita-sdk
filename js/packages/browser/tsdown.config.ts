import { defineConfig } from 'tsdown';

// The common code (`../shared`) goes inside: the site gets zero dependencies. The framework integrations (SvelteKit,
// Nuxt, Next) are entries of their own, which only load when the site imports them and share the client with the
// main one. Not minified in the package: the site's bundler minifies, and whoever audits it can read what will run.
export default defineConfig({
	entry: ['src/index.ts', 'src/sveltekit.ts', 'src/nuxt.ts', 'src/next.ts'],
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
