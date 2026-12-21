// The SDK inside a real process: the unhandled error and SIGTERM.
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { afterEach, beforeEach, describe, expect, test } from 'vitest';

import { fakeIngest, type FakeIngest } from './server.ts';

const fixture = fileURLToPath(new URL('./fixtures/crash.mjs', import.meta.url));
let ingest: FakeIngest;

beforeEach(async () => {
	ingest = await fakeIngest();
});
afterEach(async () => ingest.close());

function run(
	mode: string,
	onStdout?: (line: string, kill: (s: NodeJS.Signals) => void) => void,
	extra: { sdk?: boolean; execArgv?: string[] } = {}
) {
	return new Promise<{
		code: number | null;
		signal: NodeJS.Signals | null;
		stderr: string;
		stdout: string;
	}>((resolve) => {
		const env = Object.fromEntries(
			Object.entries(process.env).filter(([k]) => !k.startsWith('FITA_'))
		);
		const child = spawn(
			process.execPath,
			[
				...(extra.execArgv ?? []),
				fixture,
				mode,
				ingest.url,
				extra.sdk === false ? 'no-sdk' : 'with-sdk'
			],
			{ env }
		);
		let stderr = '';
		let stdout = '';
		child.stderr.on('data', (d: Buffer) => (stderr += d.toString()));
		child.stdout.on('data', (d: Buffer) => {
			stdout += d.toString();
			onStdout?.(d.toString(), (s) => child.kill(s));
		});
		child.on('exit', (code, signal) => resolve({ code, signal, stderr, stdout }));
	});
}

describe('the process', () => {
	test('an error nobody handles: sends it, writes to stderr and exits with 1, as Node would', async () => {
		const result = await run('crash');
		expect(result.code).toBe(1);
		expect(result.stderr).toContain('crashed without handling');
		const [req] = await ingest.waitFor('/api/1/envelope/');
		const event = JSON.parse(req!.body.split('\n')[2]!);
		expect(event.exception.values.at(-1)).toMatchObject({
			value: 'crashed without handling',
			mechanism: { type: 'onuncaughtexception', handled: false }
		});
	});

	test('an app that handles its own error decides: the SDK sends and ends nothing', async () => {
		const result = await run('handled');
		expect(result.code).toBe(0);
		expect(result.stdout).toContain('the app handled it');
		await ingest.waitFor('/api/1/envelope/');
	});

	test('close returns in time and sends the logs, even with a trace that never finishes flushing', async () => {
		const result = await run('close-hanging');
		expect(result.stderr).toBe('');
		expect(result.code).toBe(0);
		expect(result.stdout.trim()).toBe('true');
		const [req] = await ingest.waitFor('/v1/logs');
		expect(req!.body).toContain('before close');
	});

	test('a script that ends without close: the log and the metrics arrive, and it ends with 0', async () => {
		const result = await run('no-close');
		expect(result.code).toBe(0);
		const logs = ingest.received.filter((r) => r.path === '/v1/logs');
		expect(logs.map((r) => r.body).join()).toContain('before the end');
		const metrics = ingest.received.filter((r) => r.path === '/v1/metrics').map((r) => r.body);
		expect(metrics).toHaveLength(1);
		expect(metrics[0]).toContain('"orders"');
		expect(metrics[0]).toContain('"process.memory.usage"');
	});

	test('with Fita silent (receives and does not answer), the script ends in 2 s, and not at the network timeout', async () => {
		ingest.status['/v1/logs'] = -1;
		const started = Date.now();
		const result = await run('no-close');
		expect(result.code).toBe(0);
		expect(Date.now() - started).toBeLessThan(5000);
	});

	// What the SDK does in the background doesn't hold the process, and the exit has a single deadline, of 2 s. With
	// the fetching of the flags left out of it, a script took 65 s to end, and 10 s even after close.
	describe('with every Fita route silent', () => {
		const ROUTES = [
			'/v1/logs',
			'/v1/events',
			'/v1/metrics',
			'/v1/traces',
			'/v1/flags',
			'/v1/flags/rules',
			'/api/1/envelope/'
		];
		const timed = async (mode: string, act?: Parameters<typeof run>[1], execArgv?: string[]) => {
			const started = Date.now();
			const result = await run(mode, act, execArgv ? { execArgv } : {});
			return { ...result, ms: Date.now() - started };
		};

		test.each([
			['one that receives and does not answer', -1],
			['one that only says 503', 503]
		])(
			'%s: a script with full queues ends in time, with its own exit code',
			async (_name, status) => {
				for (const route of ROUTES) ingest.status[route] = status;
				const result = await timed('full-queues');
				expect(result.code).toBe(7);
				expect(result.ms).toBeLessThan(3500);
			}
		);

		test('a script that only turns the SDK on ends at once', async () => {
			for (const route of ROUTES) ingest.status[route] = -1;
			const result = await timed('start-only');
			expect(result.code).toBe(0);
			expect(result.ms).toBeLessThan(1500);
		});

		// Node 22 does a GC already at startup: the process's own number, by itself, isn't worth waiting for on exit
		test("the process's own GC does not hold the exit", async () => {
			for (const route of ROUTES) ingest.status[route] = -1;
			const result = await timed('start-only-gc', undefined, ['--expose-gc']);
			expect(result.code).toBe(0);
			expect(result.ms).toBeLessThan(1500);
		});

		test('close says false at its timeout, and the process ends there', async () => {
			for (const route of ROUTES) ingest.status[route] = -1;
			const result = await timed('close');
			expect(result.code).toBe(0);
			expect(result.stdout.trim()).toBe('false');
			expect(result.ms).toBeLessThan(2500);
		});

		test('ready waits for its timeout, and the script continues', async () => {
			for (const route of ROUTES) ingest.status[route] = -1;
			const result = await timed('ready');
			expect(result.code).toBe(0);
			expect(result.stdout.trim()).toBe('ready false');
			expect(result.ms).toBeLessThan(2500);
		});

		test('the error nobody handles and SIGTERM end in time too', async () => {
			for (const route of ROUTES) ingest.status[route] = -1;
			const crash = await timed('crash');
			expect(crash.code).toBe(1);
			expect(crash.ms).toBeLessThan(3500);
			const term = await timed('sigterm', (line, kill) => {
				if (line.includes('up')) kill('SIGTERM');
			});
			expect(term.signal).toBe('SIGTERM');
			expect(term.ms).toBeLessThan(3500);
		});
	});

	test('with Fita unreachable, the app ends on its own at once', async () => {
		const started = Date.now();
		const result = await run('unreachable');
		expect(result.code).toBe(0);
		expect(Date.now() - started).toBeLessThan(3000);
	});

	test('with Fita unreachable, close waits only for the timeout and says false', async () => {
		const started = Date.now();
		const result = await run('unreachable-close');
		expect(result.code).toBe(0);
		expect(result.stdout.trim()).toBe('false');
		expect(Date.now() - started).toBeGreaterThanOrEqual(800);
		expect(Date.now() - started).toBeLessThan(4000);
	});

	test('SIGTERM: sends what is left and ends because of the signal', async () => {
		const result = await run('sigterm', (line, kill) => {
			if (line.includes('up')) kill('SIGTERM');
		});
		expect(result.signal).toBe('SIGTERM');
		const [req] = await ingest.waitFor('/v1/logs');
		expect(req!.body).toContain('before sigterm');
	});

	describe('the unhandled promise rejection: sends it, and the process does what it would do without the SDK', () => {
		const envelopes = async (count = 1) => {
			const got = await ingest.waitFor('/api/1/envelope/', count);
			// wait a little longer: a second send of the same error would arrive here
			await new Promise((r) => setTimeout(r, 300));
			return ingest.received
				.filter((r) => r.path === '/api/1/envelope/')
				.map((r) => JSON.parse(r.body.split('\n')[2]!) as Record<string, any>)
				.concat(got.length ? [] : []);
		};

		test('nobody handles it: exits with 1 as without the SDK, and the error goes only once', async () => {
			const bare = await run('rejection', undefined, { sdk: false });
			const result = await run('rejection');
			expect(bare.code).toBe(1);
			expect(result.code).toBe(bare.code);
			expect(result.stderr).toContain('rejected without handling');
			const events = await envelopes();
			expect(events).toHaveLength(1);
			expect(events[0]!.exception.values.at(-1)).toMatchObject({
				value: 'rejected without handling',
				mechanism: { type: 'onunhandledrejection', handled: false }
			});
		});

		test('rejected with a text: exits with 1, and goes only once', async () => {
			const bare = await run('rejection-text', undefined, { sdk: false });
			const result = await run('rejection-text');
			expect(result.code).toBe(bare.code);
			expect(result.stderr).toContain('just text');
			expect(await envelopes()).toHaveLength(1);
		});

		test('the app has its own listener: the app decides, and the process carries on as without the SDK', async () => {
			const bare = await run('rejection-app', undefined, { sdk: false });
			const result = await run('rejection-app');
			expect(bare.code).toBe(0);
			expect(result.code).toBe(0);
			expect(result.stdout).toContain('the app handled it: rejected without handling');
			expect(await envelopes()).toHaveLength(1);
		});

		test('the app only handles uncaughtException: it gets the rejection, as without the SDK', async () => {
			const bare = await run('rejection-uncaught-app', undefined, { sdk: false });
			const result = await run('rejection-uncaught-app');
			expect(bare.stdout).toContain('(unhandledRejection)');
			expect(result.code).toBe(bare.code);
			expect(result.stdout).toBe(bare.stdout);
			expect(await envelopes()).toHaveLength(1);
		});

		test('with --unhandled-rejections=strict: exits with 1, and goes only once', async () => {
			const execArgv = ['--unhandled-rejections=strict'];
			const bare = await run('rejection-strict', undefined, { sdk: false, execArgv });
			const result = await run('rejection-strict', undefined, { execArgv });
			expect(result.code).toBe(bare.code);
			expect(await envelopes()).toHaveLength(1);
		});

		test('with --unhandled-rejections=warn: the process carries on, as without the SDK', async () => {
			const execArgv = ['--unhandled-rejections=warn'];
			const bare = await run('rejection', undefined, { sdk: false, execArgv });
			const result = await run('rejection', undefined, { execArgv });
			expect(bare.code).toBe(0);
			expect(result.code).toBe(0);
			expect(await envelopes()).toHaveLength(1);
		});
	});
});

// `node --import @fita-sh/node/register`: everything from the environment, without a line in the app.
describe('register', () => {
	const register = fileURLToPath(new URL('../dist/register.js', import.meta.url));
	const script = `
		const on = (name) => Symbol.for(name) in globalThis;
		console.log('from the app', on('fita.sh/node'), on('fita.sh/node-tracing/started'));`;

	const start = (cwd: string, env: Record<string, string>) =>
		new Promise<{ code: number | null; stdout: string; stderr: string }>((resolve) => {
			// `pnpm exec`'s NODE_PATH would find the tracing package from anywhere
			const inherited = Object.fromEntries(
				Object.entries(process.env).filter(([k]) => !k.startsWith('FITA_') && k !== 'NODE_PATH')
			);
			const child = spawn(
				process.execPath,
				['--import', register, '--input-type=module', '-e', script],
				{ cwd: fileURLToPath(new URL(cwd, import.meta.url)), env: { ...inherited, ...env } }
			);
			let stdout = '';
			let stderr = '';
			child.stdout.on('data', (d: Buffer) => (stdout += d.toString()));
			child.stderr.on('data', (d: Buffer) => (stderr += d.toString()));
			child.on('exit', (code) => resolve({ code, stdout, stderr }));
		});

	test('turns the SDK on from the environment; without the tracing package in the app, only the SDK', async () => {
		const env = {
			FITA_KEY: 'fita_br_sec_test1234567890',
			FITA_HOST: ingest.url,
			FITA_RELEASE: 'test'
		};
		const result = await start('..', { ...env, FITA_SERVICE: 'from-register' });
		expect(result).toEqual({ code: 0, stdout: 'from the app true false\n', stderr: '' });
		const [line] = JSON.parse((await ingest.waitFor('/v1/logs'))[0]!.body) as unknown[];
		expect(line).toMatchObject({ service: 'from-register', logger: 'console' });
	});

	test('with the tracing package in the app, turns both on', async () => {
		const env = {
			FITA_KEY: 'fita_br_sec_test1234567890',
			FITA_HOST: ingest.url,
			FITA_RELEASE: 'test'
		};
		const result = await start('../../node-tracing', env);
		expect(result).toEqual({ code: 0, stdout: 'from the app true true\n', stderr: '' });
	});

	test('with FITA_ENABLED=false, turns nothing on and warns about nothing', async () => {
		const result = await start('../../node-tracing', { FITA_ENABLED: 'false' });
		expect(result).toEqual({ code: 0, stdout: 'from the app false false\n', stderr: '' });
	});
});
