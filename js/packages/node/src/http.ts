/**
 * The SDK's `fetch`, which doesn't hold the process.
 *
 * Node's `fetch` keeps the process alive until the response, and there is no way to let go of it. With Fita silent,
 * fetching the flags and every send held the end of the script for the network's whole timeout: `beforeExit`, which
 * is what knows the app has finished, only came after them. Here the socket is let go (`unref`), and the SDK decides
 * how long it waits: the app's `ready`, `flush` and `close`, and the 2 s on exit.
 *
 * `unref` has no effect while the connection isn't made: an address that swallows the packets (a firewall) would hold
 * the process just the same. That is why the connection has a short timeout, and the exit doesn't try again after it.
 * Only the DNS lookup escapes this: Node doesn't cancel it, and a DNS server that doesn't answer holds the exit for
 * the system's timeout.
 *
 * It is `fetch` only in what the SDK uses: text or bytes in the body, `signal`, and no redirect followed.
 */

import { AsyncResource, executionAsyncId } from 'node:async_hooks';
import { Agent as HttpAgent, request as httpRequest } from 'node:http';
import { Agent as HttpsAgent, request as httpsRequest } from 'node:https';

// the environment's proxy, when the app asks Node to use it (an agent of our own doesn't inherit it by itself)
const viaProxy =
	process.env['NODE_USE_ENV_PROXY'] === '1' ||
	[...process.execArgv, ...(process.env['NODE_OPTIONS'] ?? '').split(/\s+/)].includes(
		'--use-env-proxy'
	);
const options = { keepAlive: true, ...(viaProxy ? { proxyEnv: process.env } : {}) };
let plain: HttpAgent | undefined;
let secure: HttpsAgent | undefined;

/** The connection timeout: long enough for TCP's second attempt, which comes after 1 s. */
const CONNECT_MS = 1500;
let connected = true;

/** The last connection wasn't made in time: trying again now would only hold the process. */
export const unreachable = (): boolean => !connected;

const EMPTY = [204, 205, 304];

/**
 * A sane context, created before any error in the app. With `--unhandled-rejections=strict`, Node 22.18 is left with
 * a broken async context (the id is `NaN`) after the rejection: a request made from there fails
 * (`ERR_INVALID_ASYNC_ID`), or the process aborts when reading the response, and the error that took the app down was
 * lost. Otherwise, the context is the caller's: that is how tracing knows the request is the SDK's own.
 */
const sane = new AsyncResource('FitaRequest');

export const backgroundFetch: typeof fetch = (input, init) =>
	Number.isNaN(executionAsyncId())
		? sane.runInAsyncScope(send, undefined, input, init)
		: send(input, init);

const send: typeof fetch = (input, init = {}) =>
	new Promise<Response>((resolve, reject) => {
		const url = new URL(input instanceof Request ? input.url : String(input));
		const body = init.body as string | Uint8Array | null | undefined;
		const headers = Object.fromEntries(new Headers(init.headers));
		if (body != null) headers['content-length'] = String(Buffer.byteLength(body));
		const https = url.protocol === 'https:';
		const req = (https ? httpsRequest : httpRequest)(url, {
			method: init.method ?? 'GET',
			headers,
			agent: https ? (secure ??= new HttpsAgent(options)) : (plain ??= new HttpAgent(options)),
			...(init.signal ? { signal: init.signal } : {})
		});
		req.on('socket', (socket) => {
			socket.unref();
			if (!socket.connecting) return;
			const late = setTimeout(() => {
				connected = false;
				req.destroy(new Error('the connection was not made in time'));
			}, CONNECT_MS);
			late.unref();
			socket.once('close', () => clearTimeout(late));
			socket.once('connect', () => {
				clearTimeout(late);
				connected = true;
				// among several addresses for the same name, the socket that connects is another one, held again
				socket.unref();
			});
		});
		req.on('error', reject);
		req.on('response', (res) => {
			const chunks: Buffer[] = [];
			res.on('data', (chunk: Buffer) => chunks.push(chunk));
			res.on('error', reject);
			res.on('end', () => {
				try {
					const status = res.statusCode ?? 0;
					const answer = new Headers();
					for (const [name, value] of Object.entries(res.headers))
						if (value !== undefined) answer.set(name, String(value));
					resolve(
						new Response(EMPTY.includes(status) ? null : Buffer.concat(chunks), {
							status,
							headers: answer
						})
					);
				} catch (error) {
					reject(new Error('the response cannot be read', { cause: error }));
				}
			});
		});
		req.end(body ?? undefined);
	});
