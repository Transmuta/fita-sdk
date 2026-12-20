// The key doesn't show up in anything the app writes by mistake: the client in a `console.log`, in JSON, in an error
// that carries it, nor in what the SDK leaves in the process while sending.
import { createServer, type Server } from 'node:http';
import { inspect } from 'node:util';
import { afterEach, beforeEach, expect, test } from 'vitest';

import { createClient } from '../src/client.ts';
import type { Fita } from '../src/types.ts';

const SECRET = 'must-not-appear-1234567890';
const KEY = `fita_br_sec_test${SECRET}`;
const deep = (value: unknown) =>
	inspect(value, { depth: 30, showHidden: true, getters: true, maxStringLength: null });

let server: Server;
let client: Fita;
let received: string[];
let seen: string[];

beforeEach(async () => {
	received = [];
	seen = [];
	// receives and doesn't answer: the requests stay in flight while the test looks
	server = createServer((req) => {
		let body = '';
		req.on('data', (c: Buffer) => (body += c.toString('latin1')));
		req.on('end', () => received.push(`${req.url} ${body}`));
	});
	await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
	const { port } = server.address() as { port: number };
	const keep = (...args: unknown[]) => void seen.push(args.map((a) => deep(a)).join(' '));
	client = createClient({
		console: { debug: keep, log: keep, info: keep, warn: keep, error: keep } as unknown as Console
	});
	client.init({
		key: KEY,
		host: `http://127.0.0.1:${port}`,
		console: false,
		captureUncaught: false,
		batch: { intervalMs: 100 }
	});
});
afterEach(async () => {
	await client.close(100);
	server.closeAllConnections();
	await new Promise((resolve) => server.close(resolve));
});

test('the client, what it leaves in the process and the error that carries it do not show the key', async () => {
	client.info('up');
	const error = Object.assign(new Error('failed', { cause: { client } }), { client });
	client.captureError(error, { client, fita: [client] });
	client.warn('with the client', { client });
	await expect.poll(() => received.length).toBeGreaterThanOrEqual(3);

	const registry = Object.getOwnPropertySymbols(globalThis)
		.filter((s) => String(s).includes('fita'))
		.map((s) => (globalThis as unknown as Record<symbol, unknown>)[s]);
	expect(registry.length).toBeGreaterThan(0);
	const dumps = {
		inspect: deep(client),
		json: JSON.stringify({ client, error }),
		// eslint-disable-next-line @typescript-eslint/no-base-to-string -- it is what an app would write by accident
		text: `${String(client)} ${Object.entries(client).join()}`,
		error: deep(error),
		registry: deep(registry),
		console: seen.join(),
		body: received.join()
	};
	for (const [where, text] of Object.entries(dumps)) expect(text, where).not.toContain(SECRET);
});

test('a wrong key does not show up in the warning either', () => {
	const other = createClient({
		console: { warn: (...args: unknown[]) => seen.push(args.join(' ')) } as unknown as Console
	});
	other.init({ key: `fita_br_api_${SECRET}` });
	other.init({ key: `anything ${SECRET}` });
	expect(seen.join()).toContain('[fita]');
	expect(seen.join()).not.toContain(SECRET);
});
