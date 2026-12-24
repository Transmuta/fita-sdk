// Drives the built SvelteKit app (e2e/sveltekit.sh) through the end-to-end scenario (e2e/README.md), as its users
// and the orchestrator would: the server runs as in production (node build, with @fita-sh/node-tracing), and this
// script only makes requests. It exits with 0 only if every answer was the expected one.
//
//   node drive.mjs scenario   the requests of the scenario, then the SDK closes
//   node drive.mjs crash      an error escapes outside any request: exits with the server's code
import { spawn } from 'node:child_process';
import { createServer } from 'node:net';
import { fileURLToPath } from 'node:url';

import { browserKey, checkCaught, inBrowser } from '../browser.mjs';

const here = fileURLToPath(new URL('.', import.meta.url));
const register = fileURLToPath(
	new URL('../../packages/node-tracing/dist/register.js', import.meta.url)
);
const mode = process.argv[2];

const port = await new Promise((resolve) => {
	const s = createServer().listen(0, '127.0.0.1', () => {
		const { port } = s.address();
		s.close(() => resolve(port));
	});
});
const base = `http://127.0.0.1:${port}`;
const page = browserKey();
const server = spawn(process.execPath, ['--import', register, 'build/index.js'], {
	cwd: here,
	env: {
		...process.env,
		PORT: String(port),
		HOST: '127.0.0.1',
		ORIGIN: base,
		// what the page's SDK gets (src/hooks.client.js): the public key, never the secret one
		PUBLIC_FITA_KEY: page.key,
		PUBLIC_FITA_HOST: page.host,
		PUBLIC_FITA_RELEASE: process.env.FITA_RELEASE ?? ''
	},
	stdio: ['ignore', 'inherit', 'inherit']
});
const exited = new Promise((resolve) => server.on('exit', (code) => resolve(code)));
// whatever happens here, the server doesn't outlive this script (it holds the orchestrator's output open)
const stop = () => {
	if (server.exitCode === null) server.kill('SIGKILL');
};
process.on('exit', stop);
process.on('uncaughtException', (error) => {
	process.stderr.write(`the driver broke: ${error?.stack ?? error}\n`);
	process.exit(2);
});

for (let i = 0; ; i++) {
	try {
		await fetch(base);
		break;
	} catch {
		if (i > 100) throw new Error('the SvelteKit server did not start');
		await new Promise((r) => setTimeout(r, 100));
	}
}

const get = async (path, session) => {
	const r = await fetch(base + path, { headers: session ? { cookie: `session=${session}` } : {} });
	return { status: r.status, body: await r.text() };
};

if (mode === 'crash') {
	await get('/v1/crash').catch(() => {});
	const late = new Promise((resolve) => setTimeout(() => resolve('late'), 30_000).unref());
	const code = await Promise.race([exited, late]);
	if (code === 'late') {
		process.stderr.write('the error that escaped did not end the server in 30 s\n');
		process.exit(2);
	}
	process.exit(code);
}

const problems = [];
const expect = (what, got, want) => {
	if (got !== want)
		problems.push(`${what}: got ${JSON.stringify(got)}, expected ${JSON.stringify(want)}`);
};
expect(
	'the request responded',
	(await get('/v1/checkout?token=must-not-leak', 'u_4932')).status,
	502
);
expect('the health probe answered', (await get('/healthz')).status, 503);
expect('the request without an error responded', (await get('/v1/stock')).status, 200);
for (const id of [1, 2]) expect(`/orders/${id}`, (await get(`/orders/${id}`)).status, 200);
expect('the route that throws answered', (await get('/v1/boom', 'u_4932')).status, 500);
expect('a page that does not exist', (await get('/nowhere')).status, 404);
const json = async (path) => {
	const { status, body } = await get(path);
	try {
		return JSON.parse(body);
	} catch {
		problems.push(`${path}: answered ${status} ${body.slice(0, 80)}`);
		return undefined;
	}
};
problems.push(...((await json('/v1/problems')) ?? []));

// in the browser: a navigation whose load breaks there, and one to the app's error(404), which is an answer
const run = process.env.FITA_RELEASE ?? '';
const { errors, warnings } = await inBrowser(`${base}/shop`, async (tab) => {
	await tab.click('a[href="/shop/88231"]');
	await tab.waitForSelector('#error');
	expect('the page that broke shows', await tab.textContent('#error'), '500 Something broke');
	await tab.goto(`${base}/shop`);
	await tab.click('a[href="/shop/missing"]');
	await tab.waitForSelector('#error');
	expect('the missing item shows', await tab.textContent('#error'), '404 No such item');
});
problems.push(
	...checkCaught(errors, {
		message: `client crashed ${run}`,
		mechanism: 'sveltekit',
		route: '/shop/[item]',
		address: '88231'
	})
);
if (warnings.length) problems.push(`the SDK warned on the page's console: ${warnings.join(' | ')}`);

expect('close', (await json('/v1/close'))?.closed, true);
server.kill('SIGTERM');
await exited;

if (problems.length > 0) {
	process.stderr.write(`the scenario failed:\n${problems.map((p) => `  ${p}`).join('\n')}\n`);
	process.exit(2);
}
