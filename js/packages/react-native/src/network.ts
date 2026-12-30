/**
 * The app's requests, through `fetch` and `XMLHttpRequest`: the `traceparent` goes on the ones to the targets, and only
 * on those; and, with device traces on, each request becomes a span, wherever it goes.
 *
 * React Native's `fetch` makes an `XMLHttpRequest` inside, and one request is seen twice: the inner one is the same
 * request, and only adds why it failed, which the `fetch` error doesn't say.
 */

import { watchCalls, type CallGlobals } from '../../shared/src/calls.ts';
import type { Guard } from '../../shared/src/guard.ts';
import type { Call, Tracer } from './traces.ts';
import { targetMatches } from './urls.ts';

type Outer = { call?: Call; failure?: string | undefined };

export type Network = {
	/** Starts watching. */
	watch: () => void;
	/** The app's `fetch` and `XMLHttpRequest` are again the ones from before. */
	unwatch: () => void;
	/** A request of the SDK's own, which nobody watches. */
	ask: (url: string) => Promise<Response>;
};

export function createNetwork(
	g: CallGlobals,
	targets: (string | RegExp)[],
	tracer: Tracer,
	guard: Guard
): Network {
	let undo: (() => void) | undefined;
	/** The `fetch` from before the first capture. */
	let original: typeof fetch | undefined;
	/** The `fetch` that was just seen, and the one running right now. */
	let seen: Outer | undefined;
	let running: Outer | undefined;

	/** Runs `send` knowing that any `XMLHttpRequest` made right then belongs to `outer`. */
	function inside<T>(outer: Outer, send: () => T): T {
		const before = running;
		running = outer;
		try {
			return send();
		} finally {
			running = before;
		}
	}

	function watch(): void {
		if (undo) return;
		const { fetch, XMLHttpRequest } = g;
		original ??= fetch;
		const calls: CallGlobals = { XMLHttpRequest };
		if (typeof fetch === 'function')
			calls.fetch = function (this: unknown, ...args) {
				const outer = seen ?? {};
				seen = undefined;
				return inside(outer, () => fetch.apply(this, args));
			};
		const unwatch = watchCalls(calls, ({ kind, method, url }, leads) => {
			const isTarget = targetMatches(url, targets);
			const outer = kind === 'xhr' ? running : undefined;
			if (outer) {
				const { call } = outer;
				return {
					traceparent: call && isTarget && !leads() ? call.traceparent : undefined,
					end: call && ((_status, failure) => void (outer.failure ??= failure))
				};
			}
			const { measures } = tracer;
			if (!isTarget && !measures) return undefined;
			const call = tracer.request(method, url);
			const mine: Outer = { call };
			if (kind === 'fetch') seen = mine;
			return {
				// a header the app already set stays
				traceparent: isTarget && !leads() ? call.traceparent : undefined,
				end: measures
					? (status, failure) =>
							guard.run('request', undefined, () => call.end(status, mine.failure ?? failure))
					: undefined
			};
		});
		const patched = calls.fetch;
		if (patched) g.fetch = patched;
		undo = () => {
			unwatch();
			if (g.fetch === patched) g.fetch = fetch;
		};
	}

	return {
		watch,
		unwatch() {
			undo?.();
			undo = undefined;
		},
		ask: (url) => inside({}, () => (original ?? g.fetch)!(url, { credentials: 'omit' }))
	};
}
