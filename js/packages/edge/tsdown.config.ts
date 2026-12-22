import { defineConfig } from 'tsdown';

// One file, with the common code (`../shared`) inside and no dependencies, for any runtime with `fetch`: Cloudflare
// Workers, Vercel Edge, Deno, Bun and Node. `neutral` keeps any Node API out of the bundle; a test checks it.
export default defineConfig({
	entry: ['src/index.ts'],
	format: 'esm',
	platform: 'neutral',
	target: 'es2022',
	dts: true,
	clean: true,
	minify: false,
	sourcemap: false,
	fixedExtension: false,
	hash: false
});
