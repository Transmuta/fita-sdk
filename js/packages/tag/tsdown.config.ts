import { readFileSync } from 'node:fs';
import { defineConfig, type UserConfig } from 'tsdown';

// The `/v1.js`: a single file, with no imports, that the site loads directly through a tag. It comes out in two forms
// of the same code: `v1.js`, minified, which is the one served (the site has no bundler to minify it), and
// `v1.readable.js`, without minifying, so whoever audits it can read what runs and test/license.test.ts can check the
// origin of each piece. The whole LICENSE goes at the start of both: rrweb and base64-arraybuffer ask for their
// notice in every copy.
const banner = `/*!\n${readFileSync(new URL('./LICENSE', import.meta.url), 'utf8').replaceAll('*/', '* /')}*/`;

const common: UserConfig = {
	entry: { v1: 'src/index.ts' },
	format: 'iife',
	platform: 'browser',
	// ES2022: rrweb's class fields go as they are, with no helper injected by the bundler
	target: 'es2022',
	dts: false,
	sourcemap: false,
	hash: false,
	// everything inside: the packages' code (by relative path) and the rrweb that browser-replay embeds
	noExternal: [/.*/]
};

export default defineConfig([
	{
		...common,
		clean: true,
		minify: false,
		outputOptions: { banner, entryFileNames: 'v1.readable.js' }
	},
	{ ...common, clean: false, minify: true, outputOptions: { banner, entryFileNames: 'v1.js' } }
]);
