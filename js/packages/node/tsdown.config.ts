import { defineConfig } from 'tsdown';

// One file per entry, with the common code (`../shared`) inside: whoever installs it gets zero dependencies. No
// minifying: the published code has to be readable by whoever audits it. The integrations (pino, Express…) are
// separate entries, which only load when the app imports them; Nest, the only one that imports the library, leaves it
// out of the package (it belongs to the app).
export default defineConfig({
	entry: [
		'src/index.ts',
		'src/register.ts',
		'src/pino.ts',
		'src/winston.ts',
		'src/bunyan.ts',
		'src/express.ts',
		'src/fastify.ts',
		'src/koa.ts',
		'src/nest.ts',
		'src/hono.ts',
		'src/next.ts',
		'src/sveltekit.ts',
		'src/nuxt.ts',
		'src/lambda.ts'
	],
	deps: { neverBundle: [/^@nestjs\//] },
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
