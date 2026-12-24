// Drives a built framework app (e2e/sveltekit.sh, next.sh, nuxt.sh) through the end-to-end scenario
// (e2e/README.md), as its users and the orchestrator would: the server runs as in production, with
// @fita-sh/node-tracing, and this only makes requests and opens pages. It exits with 0 only if every answer was the
// expected one.
//
//   scenario   the server's requests, then the app's browser steps, then the SDK closes
//   crash      an error escapes outside any request; the run exits with the code it ends with
import { spawn } from 'node:child_process';
import { createServer } from 'node:net';
import { fileURLToPath } from 'node:url';

import { browserKey } from './browser.mjs';

const register = fileURLToPath(
	new URL('../packages/node-tracing/dist/register.js', import.meta.url)
);

const freePort = () =>
	new Promise((resolve) => {
		const s = createServer().listen(0, '127.0.0.1', () => {
			const { port } = s.address();
			s.close(() => resolve(port));
		});
	});

/**
 * Runs the scenario against the app in `cwd`, started with `node --import <tracing> ...args`.
 *
 * - `env(page)`: the app's own variables for the page's SDK (`page` has the public key and host, never the secret).
 * - `browser(base, expect)`: the app's steps in a real Chromium; returns the problems it found.
 * - `survives`: the framework keeps the process up when an error escapes (Nitro, Next): `crash` then ends the run
 *   with 1 and the error, as a process the error ended would, once the SDK has sent what it had.
 */
export async function drive({ cwd, args, env = () => ({}), browser, survives = false }) {
	const mode = process.argv[2];
	// FITA_SITE_PORT, when the test Fita has to know the page's address (it accepts the public key's logs only from the
	// addresses set in the project), as in the browser's scenario
	const port = Number(process.env.FITA_SITE_PORT) || (await freePort());
	const base = `http://127.0.0.1:${port}`;
	// `{port}` in the arguments is the port chosen here
	const argv = args.map((arg) => (arg === '{port}' ? String(port) : arg));
	const server = spawn(process.execPath, ['--import', register, ...argv], {
		cwd,
		env: {
			...process.env,
			PORT: String(port),
			HOST: '127.0.0.1',
			HOSTNAME: '127.0.0.1',
			ORIGIN: base,
			NODE_ENV: 'production',
			...env(browserKey())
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
			if (i > 300 || server.exitCode !== null) throw new Error('the server did not start');
			await new Promise((r) => setTimeout(r, 100));
		}
	}

	const get = async (path, session) => {
		const r = await fetch(base + path, {
			headers: session ? { cookie: `session=${session}` } : {}
		});
		return { status: r.status, body: await r.text() };
	};
	const json = async (path) => {
		const { status, body } = await get(path);
		try {
			return JSON.parse(body);
		} catch {
			problems.push(`${path}: answered ${status} ${body.slice(0, 80)}`);
			return undefined;
		}
	};
	const problems = [];
	const expect = (what, got, want) => {
		if (got !== want)
			problems.push(`${what}: got ${JSON.stringify(got)}, expected ${JSON.stringify(want)}`);
	};

	if (mode === 'crash') {
		await get('/v1/crash').catch(() => {});
		const late = new Promise((resolve) => setTimeout(() => resolve('late'), 30_000).unref());
		if (survives) {
			// the framework traps the error and keeps serving: the SDK sent it, and close waits for that
			await new Promise((r) => setTimeout(r, 1000));
			const closed = (await json('/v1/close'))?.closed;
			server.kill('SIGTERM');
			await exited;
			if (closed !== true) {
				process.stderr.write(`the SDK did not close: ${problems.join(' | ')}\n`);
				process.exit(2);
			}
			process.stderr.write(`unhandled crash ${process.env.FITA_RELEASE ?? ''}\n`);
			process.exit(1);
		}
		const code = await Promise.race([exited, late]);
		if (code === 'late') {
			process.stderr.write('the error that escaped did not end the server in 30 s\n');
			process.exit(2);
		}
		process.exit(code);
	}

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
	problems.push(...((await json('/v1/problems')) ?? []));
	if (browser) problems.push(...(await browser(base, expect)));
	expect('close', (await json('/v1/close'))?.closed, true);
	server.kill('SIGTERM');
	await exited;

	if (problems.length > 0) {
		process.stderr.write(`the scenario failed:\n${problems.map((p) => `  ${p}`).join('\n')}\n`);
		process.exit(2);
	}
}
