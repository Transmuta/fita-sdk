// Drives the Worker (e2e/edge.sh) on workerd through the end-to-end scenario (e2e/README.md): workerd runs as
// `wrangler dev` would, and this script only makes requests. It exits with 0 only if every answer was the expected one.
//
//   node drive.mjs scenario   the requests of the scenario, then the SDK closes
//   node drive.mjs crash      an error escapes the handler: it reaches Fita, and the run exits with 1, as a process
//                             the error ended would (a Worker has no process to end)
import { spawn } from 'node:child_process';
import { createServer } from 'node:net';
import { fileURLToPath } from 'node:url';

const here = fileURLToPath(new URL('.', import.meta.url));
const mode = process.argv[2];

const port = await new Promise((resolve) => {
	const s = createServer().listen(0, '127.0.0.1', () => {
		const { port } = s.address();
		s.close(() => resolve(port));
	});
});
const base = `http://127.0.0.1:${port}`;
const workerd = fileURLToPath(new URL('./node_modules/.bin/workerd', import.meta.url));
const server = spawn(workerd, ['serve', 'config.capnp', `--socket-addr=http=127.0.0.1:${port}`], {
	cwd: here,
	env: process.env,
	stdio: ['ignore', 'inherit', 'inherit']
});
const exited = new Promise((resolve) => server.on('exit', (code) => resolve(code)));
// whatever happens here, workerd doesn't outlive this script (it holds the orchestrator's output open)
process.on('exit', () => server.exitCode === null && server.kill('SIGKILL'));
process.on('uncaughtException', (error) => {
	process.stderr.write(`the driver broke: ${error?.stack ?? error}\n`);
	process.exit(2);
});

for (let i = 0; ; i++) {
	try {
		await fetch(`${base}/v1/problems`);
		break;
	} catch {
		if (i > 100) throw new Error('workerd did not start');
		await new Promise((r) => setTimeout(r, 100));
	}
}

const get = async (path, session) => {
	const r = await fetch(base + path, { headers: session ? { cookie: `session=${session}` } : {} });
	return { status: r.status, body: await r.text() };
};
const problems = [];
const expect = (what, got, want) => {
	if (got !== want)
		problems.push(`${what}: got ${JSON.stringify(got)}, expected ${JSON.stringify(want)}`);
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

if (mode === 'crash') {
	expect('the handler that throws answered', (await get('/v1/crash')).status, 500);
	// the error goes after the response, through waitUntil: the next request is served by the same isolate
	expect('close', (await json('/v1/close'))?.closed, true);
	server.kill('SIGTERM');
	await exited;
	if (problems.length > 0) {
		process.stderr.write(`the crash failed:\n${problems.map((p) => `  ${p}`).join('\n')}\n`);
		process.exit(2);
	}
	process.stderr.write(
		`Error: unhandled crash ${process.env.FITA_RELEASE ?? ''} (escaped the Worker's handler)\n`
	);
	process.exit(1);
}

expect(
	'the request responded',
	(await get('/v1/checkout?token=must-not-leak', 'u_4932')).status,
	502
);
expect('the request without an error responded', (await get('/v1/stock')).status, 200);
problems.push(...((await json('/v1/problems')) ?? []));
expect('close', (await json('/v1/close'))?.closed, true);
server.kill('SIGTERM');
await exited;

if (problems.length > 0) {
	process.stderr.write(`the scenario failed:\n${problems.map((p) => `  ${p}`).join('\n')}\n`);
	process.exit(2);
}
