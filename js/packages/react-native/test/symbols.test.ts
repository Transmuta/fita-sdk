// The source map upload against a server on this machine, which keeps what arrived and answers whatever the test
// tells it to, through the real entry point (https://fita.sh/docs/sdk, "Symbols").
import { execFileSync, spawn } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { createServer, type Server } from 'node:http';
import type { AddressInfo } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { gunzipSync } from 'node:zlib';
import { afterEach, beforeEach, expect, test } from 'vitest';

import { run } from '../src/symbols.ts';

const SECRET = 'fita_br_sec_test1234567890';
const MAP = JSON.stringify({ version: 3, sources: ['App.js'], names: [], mappings: 'AAAA' });

type Reply = { status: number; body: unknown; headers?: Record<string, string> };
type Got = { method: string; url: string; auth: string | undefined; body: Buffer };

const READY: Reply = { status: 200, body: { id: 'up1', state: 'ready', files: 1 } };
const failure = (code: string, message: string) => ({ error: { code, message } });

let server: Server;
let host: string;
let dir: string;
let map: string;
let got: Got[];
let replies: Reply[];
let waits: number[];
let said: string[];
let onRequest: (() => void) | undefined;

beforeEach(async () => {
	got = [];
	waits = [];
	said = [];
	replies = [READY];
	onRequest = undefined;
	dir = mkdtempSync(join(tmpdir(), 'fita-map-'));
	map = join(dir, 'index.android.bundle.map');
	writeFileSync(map, MAP);
	server = createServer((req, res) => {
		const chunks: Buffer[] = [];
		req.on('data', (chunk: Buffer) => chunks.push(chunk));
		req.on('end', () => {
			onRequest?.();
			got.push({
				method: req.method!,
				url: req.url!,
				auth: req.headers.authorization,
				body: Buffer.concat(chunks)
			});
			const reply = replies.length > 1 ? replies.shift()! : replies[0]!;
			res.writeHead(reply.status, { 'content-type': 'application/json', ...reply.headers });
			res.end(JSON.stringify(reply.body));
		});
	});
	await new Promise<void>((done) => server.listen(0, '127.0.0.1', done));
	host = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
});

afterEach(async () => {
	server.closeAllConnections();
	await new Promise((done) => server.close(done));
	rmSync(dir, { recursive: true, force: true });
	// the key never goes to the console or the URL
	expect(said.join('\n')).not.toContain('test1234567890');
	for (const g of got) expect(g.url).not.toContain('test1234567890');
});

const go = (args: string[], env: Record<string, string> = {}) =>
	run(args, {
		env: { FITA_KEY: SECRET, FITA_HOST: host, ...env },
		out: (line) => said.push(line),
		err: (line) => said.push(line),
		sleep: async (ms) => void waits.push(ms)
	});

test('sends the map gzipped, with the version and the name of the bundle the stack carries', async () => {
	expect(await go([map, '--release', '2.14.1+88 beta'])).toBe(0);
	expect(got).toHaveLength(1);
	expect(got[0]!.method).toBe('POST');
	expect(got[0]!.auth).toBe(`Bearer ${SECRET}`);
	expect(gunzipSync(got[0]!.body).toString()).toBe(MAP);
	expect(got[0]!.url).toBe(
		'/v1/symbols?release=2.14.1%2B88%20beta&path=~%2Findex.android.bundle&name=index.android.bundle.map'
	);
	expect(said.join('\n')).toContain('index.android.bundle: ready');
});

test('on iOS, the name comes from the file or from --bundle, and the version, from FITA_RELEASE', async () => {
	const ios = join(dir, 'main.jsbundle.map');
	writeFileSync(ios, MAP);
	expect(await go([ios], { FITA_RELEASE: '2.14.1' })).toBe(0);
	const other = join(dir, 'app.map');
	writeFileSync(other, MAP);
	expect(await go([other, '--release=2.14.1'])).toBe(1);
	expect(said.join('\n')).toContain('--bundle main.jsbundle');
	expect(await go([other, '--release=2.14.1', '--bundle=main.jsbundle'])).toBe(0);
	expect(got.map((g) => new URL(g.url, host).searchParams.get('path'))).toEqual([
		'~/main.jsbundle',
		'~/main.jsbundle'
	]);
});

test('on a 202, asks every 2 seconds until it is ready', async () => {
	const processing = { id: 'up 1', state: 'processing' };
	replies = [{ status: 202, body: processing }, { status: 200, body: processing }, READY];
	expect(await go([map, '--release', '1'])).toBe(0);
	expect(got.map((g) => `${g.method} ${g.url.split('?')[0]}`)).toEqual([
		'POST /v1/symbols',
		'GET /v1/symbols/up%201',
		'GET /v1/symbols/up%201'
	]);
	expect(got[2]!.auth).toBe(`Bearer ${SECRET}`);
	expect(waits).toEqual([2000, 2000]);
});

test("on a 422, and on a GET that says failed, shows Fita's sentence and exits with an error", async () => {
	const failed = {
		id: 'up1',
		state: 'failed',
		...failure('invalid_mappings', 'The map is cut off.')
	};
	replies = [{ status: 422, body: failed }];
	expect(await go([map, '--release', '1'])).toBe(1);
	expect(said.join('\n')).toContain('The map is cut off.');
	expect(got).toHaveLength(1);
	said = [];
	replies = [
		{ status: 202, body: { id: 'up1', state: 'processing' } },
		{ status: 200, body: failed }
	];
	expect(await go([map, '--release', '1'])).toBe(1);
	expect(said.join('\n')).toContain('The map is cut off.');
});

test('on a 503, waits for the Retry-After and tries again, up to 3 times', async () => {
	const busy = {
		status: 503,
		body: failure('unavailable', 'Try again in a moment.'),
		headers: { 'retry-after': '7' }
	};
	replies = [busy, READY];
	expect(await go([map, '--release', '1'])).toBe(0);
	expect(waits).toEqual([7000]);
	got = [];
	replies = [busy];
	expect(await go([map, '--release', '1'])).toBe(1);
	expect(got).toHaveLength(4);
	expect(said.join('\n')).toContain('Gave up after 4 attempts');
});

test('offline, tries again and gives up with an error', async () => {
	expect(await go([map, '--release', '1'], { FITA_HOST: 'http://127.0.0.1:1' })).toBe(1);
	expect(waits).toEqual([2000, 4000, 8000]);
	expect(said.join('\n')).toContain('no answer from http://127.0.0.1:1');
});

test('a rejection (400, 401, 403, 413) and a redirect are not repeated', async () => {
	for (const status of [400, 401, 403, 413]) {
		got = [];
		replies = [{ status, body: failure('x', `rejected ${status}`) }];
		expect(await go([map, '--release', '1'])).toBe(1);
		expect(got).toHaveLength(1);
		expect(said.join('\n')).toContain(`rejected ${status}`);
	}
	got = [];
	replies = [{ status: 302, body: {}, headers: { location: `${host}/other` } }];
	expect(await go([map, '--release', '1'])).toBe(1);
	expect(got).toHaveLength(1);
});

test('the public key, the API one, a missing one and HTTP to another machine are rejected before sending', async () => {
	const args = [map, '--release', '1'];
	expect(await go(args, { FITA_KEY: 'fita_br_pub_test1234567890' })).toBe(1);
	expect(said.join('\n')).toContain('is the public one');
	expect(await go(args, { FITA_KEY: 'fita_br_api_test1234567890' })).toBe(1);
	expect(await go(args, { FITA_KEY: '' })).toBe(1);
	expect(said.join('\n')).toContain('no key');
	expect(await go(args, { FITA_HOST: 'http://collector.example' })).toBe(1);
	expect(said.join('\n')).toContain('HTTPS');
	expect(got).toHaveLength(0);
});

test('without the version, without the map or with an unknown argument, exits with an error', async () => {
	expect(await go([map])).toBe(1);
	expect(said.join('\n')).toContain('--release is missing');
	expect(await go([join(dir, 'x.bundle.map'), '--release', '1'])).toBe(1);
	expect(said.join('\n')).toContain('no map found');
	expect(await go([])).toBe(64);
	expect(await go([map, '--nothing'])).toBe(64);
	expect(await go(['--help'])).toBe(0);
	expect(got).toHaveLength(0);
});

// the package's file, in a real process, as the app's build runs it
function command(env: Record<string, string> = {}): Promise<{ code: number | null; text: string }> {
	const file = new URL('../dist/symbols.js', import.meta.url);
	const child = spawn(process.execPath, [fileURLToPath(file), map, '--release', '1'], {
		env: { PATH: process.env['PATH'], FITA_KEY: SECRET, FITA_HOST: host, ...env }
	});
	let text = '';
	child.stdout.on('data', (chunk: Buffer) => (text += chunk.toString()));
	child.stderr.on('data', (chunk: Buffer) => (text += chunk.toString()));
	return new Promise((done) =>
		child.on('close', (code) => {
			said.push(text);
			done({ code, text });
		})
	);
}

test('the key does not follow a redirect, neither when sending nor when asking', async () => {
	const stolen: string[] = [];
	const other = createServer((req, res) => {
		stolen.push(`${req.url} ${req.headers.authorization}`);
		res.end('{"state":"ready"}');
	});
	await new Promise<void>((done) => other.listen(0, '127.0.0.1', done));
	const location = `http://127.0.0.1:${(other.address() as AddressInfo).port}/v1/symbols`;
	for (const status of [301, 302, 303, 307, 308]) {
		const away = { status, body: {}, headers: { location } };
		for (const answers of [
			[away],
			[{ status: 202, body: { id: 'up1', state: 'processing' } }, away]
		]) {
			replies = answers;
			expect(await go([map, '--release', '1'])).toBe(1);
			expect(said.join('\n')).toContain('redirect');
		}
	}
	replies = [{ status: 307, body: {}, headers: { location } }];
	expect((await command()).code).toBe(1);
	other.closeAllConnections();
	await new Promise((done) => other.close(done));
	expect(stolen).toEqual([]);
});

test("the key does not show in ps or in the process's output", async () => {
	const seen: string[] = [];
	onRequest = () => seen.push(execFileSync('ps', ['-axww', '-o', 'args'], { encoding: 'utf8' }));
	// random: the test one may be in the command of whoever runs the suite
	const own = `fita_br_sec_${crypto.randomUUID()}`;
	const sentOne = await command({ FITA_KEY: own });
	expect(sentOne.code).toBe(0);
	expect(got[0]!.auth).toBe(`Bearer ${own}`);
	expect(sentOne.text).not.toContain(own);
	expect(seen).toHaveLength(1);
	expect(seen[0]).toContain('symbols.js');
	expect(seen[0]).not.toContain(own);
	// not even when the answer returns it
	const body = { state: 'failed', ...failure('x', `received Bearer ${SECRET}`) };
	replies = [{ status: 422, body }];
	const { code, text } = await command();
	expect(code).toBe(1);
	expect(text).toContain('received Bearer [redacted]');
});

// "fita-symbols" is free on npm: `npx fita-symbols` outside a project with the package would download the one
// of whoever registered it, with the key in the environment. The command is the file inside the package, and
// no text teaches anything else
test('the package does not create a command npx would look for on npm', async () => {
	const read = (name: string) => readFileSync(new URL(`../${name}`, import.meta.url), 'utf8');
	expect(JSON.parse(read('package.json'))).not.toHaveProperty('bin');
	await go(['--help']);
	for (const text of [read('README.md'), said.join('\n')]) {
		expect(text).not.toMatch(/fita-symbols/);
		expect(text).toContain('node node_modules/@fita-sh/react-native/dist/symbols.js');
	}
});
