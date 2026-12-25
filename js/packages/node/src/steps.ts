/**
 * The request's steps (contract/breadcrumbs.json), through Node's own diagnostics channels, without touching `http`,
 * `fetch` or the framework:
 *
 *   - each request the HTTP server receives opens a context of its own, before the app sees it, so its logs and
 *     outgoing requests go with its error and with nobody else's;
 *   - each outgoing request (`http`, `https` and `fetch`) becomes a step, with the method, the URL without the query,
 *     the fragment and what in the path can be a secret, and the status code. The SDK's own requests to Fita are
 *     not steps.
 *
 * The step is written to the trail of the request that made the call, read when the call starts: the response comes
 * back in the socket's context, not the caller's.
 */

import { subscribe, unsubscribe } from 'node:diagnostics_channel';

import { deviceOf } from '../../shared/src/device.ts';
import { attempt } from '../../shared/src/safe.ts';
import { cleanUrl, type Trail } from '../../shared/src/trail.ts';
import type { Scopes } from './scope.ts';

type Pending = { trail: Trail; method: string; url: string };
type Message = { request?: unknown; response?: unknown };

const text = (value: unknown): string => (typeof value === 'string' ? value : '');

/**
 * Watches until the returned function is called. `fita` is the origin of Fita's host, whose requests are left out;
 * without `outgoing` only the contexts open, for what goes without breadcrumbs; `fullPaths` keeps the whole path of each URL, with what can be a secret in it (contract/breadcrumbs.json).
 */
export function watchSteps(
	scopes: Scopes,
	host: string,
	{ outgoing = true, fullPaths = false }: { outgoing?: boolean; fullPaths?: boolean } = {}
): () => void {
	const fita = attempt(() => new URL(host).origin, host);
	const pending = new WeakMap<object, Pending>();

	function begin(request: unknown, method: unknown, url: string): void {
		const trail = scopes.context()?.trail;
		if (!trail || !request || typeof request !== 'object') return;
		const clean = cleanUrl(url, { fullPaths });
		if (!clean || attempt(() => new URL(url).origin, '') === fita) return;
		pending.set(request, { trail, method: text(method).toUpperCase() || 'GET', url: clean });
	}

	function end(request: unknown, status: unknown): void {
		if (!request || typeof request !== 'object') return;
		const step = pending.get(request);
		if (!step) return;
		pending.delete(request);
		step.trail.add({
			category: 'http',
			type: 'http',
			data: {
				method: step.method,
				url: step.url,
				...(typeof status === 'number' ? { status_code: status } : {})
			}
		});
	}

	// each handler is its own `try`: another message format, in another version of Node, only loses the step
	const handlers: Record<string, (message: unknown) => void> = {
		'http.server.request.start': (m) => {
			const r = (m as Message).request as { headers?: Record<string, unknown> } | undefined;
			scopes.enterRequest(
				attempt(() => deviceOf(r?.headers?.['user-agent']), undefined),
				r
			);
		},
		'http.client.request.start': (m) => {
			const r = (m as Message).request as {
				method?: unknown;
				protocol?: unknown;
				path?: unknown;
				getHeader?: (name: string) => unknown;
			};
			const host = text(r?.getHeader?.('host'));
			if (host) begin(r, r.method, `${text(r.protocol) || 'http:'}//${host}${text(r.path)}`);
		},
		'http.client.response.finish': (m) =>
			end(
				(m as Message).request,
				((m as Message).response as { statusCode?: unknown })?.statusCode
			),
		'http.client.request.error': (m) => end((m as Message).request, undefined),
		'undici:request:create': (m) => {
			const r = (m as Message).request as { origin?: unknown; path?: unknown; method?: unknown };
			const origin = r?.origin instanceof URL ? r.origin.origin : text(r?.origin);
			begin(r, r?.method, `${origin}${text(r?.path)}`);
		},
		'undici:request:headers': (m) =>
			end(
				(m as Message).request,
				((m as Message).response as { statusCode?: unknown })?.statusCode
			),
		'undici:request:error': (m) => end((m as Message).request, undefined)
	};
	const watched = Object.entries(handlers).filter(
		([name]) => outgoing || name === 'http.server.request.start'
	);
	const wrapped = watched.map(([name, handler]) => {
		const safe = (message: unknown) => {
			try {
				handler(message);
			} catch {
				// a step is never worth the app's request
			}
		};
		subscribe(name, safe);
		return () => void unsubscribe(name, safe);
	});
	return () => {
		for (const stop of wrapped) stop();
	};
}
