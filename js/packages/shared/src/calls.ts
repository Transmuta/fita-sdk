/**
 * The calls the app makes through `fetch` and `XMLHttpRequest`, in the browser and in React Native: whoever is
 * watching (tracing, breadcrumbs, session replay) says which header to add and what to do at the end, and the
 * patching of both lives only here.
 *
 * The app's call always goes out, and unchanged: whatever goes wrong here stays here, and when in doubt the call
 * goes as it came.
 */

export type SiteCall = { kind: 'fetch' | 'xhr'; method: string; url: string };

export type Watched = {
	/** The `traceparent` to add to the call. */
	traceparent?: string | undefined;
	/** The end: the status, or 0 and why there was no response (`network`, `timeout`, `abort`). Must not throw. */
	end?: ((status: number, failure?: string) => void) | undefined;
};

/** `leads` says whether the call already carries a `traceparent`: one set by the app stays. */
type OnCall = (call: SiteCall, leads: () => boolean) => Watched | undefined;

type Method = (this: object, ...args: unknown[]) => unknown;
/** Where `fetch` and `XMLHttpRequest` come from: the page, or React Native's global. */
export type CallGlobals = {
	fetch?: typeof fetch | undefined;
	XMLHttpRequest?: { prototype: object } | undefined;
};

/** The failure by the name of the `fetch` error; anything else is the network. */
const FAILURES: Record<string, string> = { AbortError: 'abort', TimeoutError: 'timeout' };

const isRequest = (value: unknown): value is Request =>
	typeof Request === 'function' && value instanceof Request;

/** The address of the call: the text, the `Request`, the `URL` or the `location`. */
function urlOf(input: unknown): string {
	const { url, href } = input as { url?: unknown; href?: unknown };
	return String(url ?? href ?? input);
}

function watchFetch(g: CallGlobals, onCall: OnCall): () => void {
	const before = g.fetch;
	if (typeof before !== 'function') return () => {};
	const patched: typeof fetch = function (this: unknown, input, init) {
		let next = init;
		let watched: Watched | undefined;
		try {
			const from = isRequest(input) ? input : undefined;
			let headers: Headers | undefined;
			const call: SiteCall = {
				kind: 'fetch',
				method: String(init?.method ?? from?.method ?? 'GET').toUpperCase(),
				url: urlOf(input)
			};
			watched = onCall(call, () => {
				// a `Request` in place of the options can't be copied: its method and body would be left behind
				if (isRequest(init)) return true;
				headers = new Headers(init?.headers ?? from?.headers);
				return headers.has('traceparent');
			});
			if (watched?.traceparent) headers?.set('traceparent', watched.traceparent);
			// once read, the ones we read are sent: the app's may be an iterator, which is now exhausted
			if (headers) next = { ...init, headers };
		} catch {
			// when in doubt, the call goes as it came
		}
		const sent = before.call(this, input, next);
		const end = watched?.end;
		if (!end) return sent;
		// the returned promise is another one, with the same result: a failure the app doesn't handle stays
		// unhandled
		return sent.then(
			(response) => {
				end(response.status);
				return response;
			},
			(error: unknown) => {
				end(0, FAILURES[(error as Error | undefined)?.name ?? ''] ?? 'network');
				throw error;
			}
		);
	};
	g.fetch = patched;
	return () => {
		if (g.fetch === patched) g.fetch = before;
	};
}

type Xhr = {
	status: number;
	addEventListener(type: string, listener: () => void, options: { once: true }): void;
};

function watchXhr(g: CallGlobals, onCall: OnCall): () => void {
	const proto = g.XMLHttpRequest?.prototype as Record<string, Method | undefined> | undefined;
	const { open, setRequestHeader, send } = proto ?? {};
	if (!proto || !open || !setRequestHeader || !send) return () => {};
	const calls = new WeakMap<object, { method: string; url: unknown; leads: boolean }>();

	const patched: Record<string, Method> = {
		open(...args) {
			calls.set(this, { method: args[0] as string, url: args[1], leads: false });
			return open.apply(this, args);
		},
		setRequestHeader(...args) {
			const call = calls.get(this);
			if (call && /^traceparent$/i.test(args[0] as string)) call.leads = true;
			return setRequestHeader.apply(this, args);
		},
		send(...args) {
			try {
				const call = calls.get(this);
				const watched =
					call &&
					onCall(
						{
							kind: 'xhr',
							method: String(call.method).toUpperCase(),
							url: urlOf(call.url)
						},
						() => call.leads
					);
				if (watched?.traceparent) setRequestHeader.call(this, 'traceparent', watched.traceparent);
				const end = watched?.end;
				if (end) {
					const xhr = this as Xhr;
					const once = { once: true } as const;
					let failure = 'network';
					for (const name of ['abort', 'timeout'])
						xhr.addEventListener(name, () => void (failure = name), once);
					xhr.addEventListener(
						'loadend',
						() => end(xhr.status, xhr.status ? undefined : failure),
						once
					);
				}
			} catch {
				// when in doubt, the call goes as it came
			}
			return send.apply(this, args);
		}
	};
	const before: Record<string, Method> = { open, setRequestHeader, send };
	Object.assign(proto, patched);
	return () => {
		for (const name of Object.keys(before))
			if (proto[name] === patched[name]) proto[name] = before[name];
	};
}

/**
 * Starts watching the calls. Returns how to undo it: a patch someone else applied later stays, and ours just passes
 * through.
 */
export function watchCalls(g: CallGlobals, onCall: OnCall): () => void {
	let on = true;
	const watch: OnCall = (call, leads) => (on ? onCall(call, leads) : undefined);
	const undo = [watchFetch(g, watch), watchXhr(g, watch)];
	return () => {
		on = false;
		for (const restore of undo) restore();
	};
}
