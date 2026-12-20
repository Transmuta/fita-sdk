/**
 * The client's way to the network: a `fetch` outside tracing that doesn't hold the process, and a single button to
 * give up. `close` and the process exit have a shorter deadline than the network's, and whatever was in flight with
 * Fita silent would be what decides when the app ends.
 */

import { promisify } from 'node:util';
import { gzip } from 'node:zlib';

import { fetchTransport, type Transport } from '../../shared/src/transport.ts';
import { untraced } from './bridge.ts';
import { backgroundFetch } from './http.ts';
import { VERSION } from './version.ts';

const TIMEOUT_MS = 10_000;

/** Who is sending, in the `user-agent` and in `sentry_client`. */
export const USER_AGENT: string = `fita-sh-node/${VERSION}`;

export type Network = {
	/** A lookup (the flag rules, the cohort), with the network's timeout and without following redirects. */
	ask(url: string, init: RequestInit): Promise<Response>;
	/** Sends a batch from the queues. */
	send: Transport;
	/** Gives up on what is in flight. Whatever comes next gets a new timeout. */
	giveUp(): void;
};

export function createNetwork(fetcher: typeof fetch = backgroundFetch): Network {
	let current = new AbortController();
	const post = fetchTransport({
		timeoutMs: TIMEOUT_MS,
		gzip: promisify<string, Uint8Array>(gzip),
		cancel: () => current.signal,
		fetch: fetcher
	});
	return {
		ask: (url, init) =>
			untraced(() =>
				fetcher(url, {
					...init,
					signal: AbortSignal.any([AbortSignal.timeout(TIMEOUT_MS), current.signal]),
					redirect: 'error'
				})
			),
		send: (request) => untraced(() => post(request)),
		giveUp() {
			current.abort();
			current = new AbortController();
		}
	};
}
