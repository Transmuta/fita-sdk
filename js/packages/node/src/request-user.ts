/**
 * The user of a request, from the `user` option of a framework integration (SvelteKit's `fitaHandle`, Nuxt's
 * `fitaNitro`), which runs before the app's own code: a value goes at once; a promise is awaited before the request
 * goes on; nothing yet (the app reads the session in a later hook or middleware) is read again whenever the request
 * needs the user, until it comes, as Sentry's `setUser` in a later hook still reaches the request.
 */

import { attempt } from '../../shared/src/safe.ts';
import { internalOf } from './internal.ts';
import type { Fita } from './types.ts';

/** The id as text, or `undefined` for nobody (yet). */
function idOf(value: unknown): string | undefined {
	if (typeof value === 'string') return value || undefined;
	return typeof value === 'number' && Number.isFinite(value) ? String(value) : undefined;
}

const isPromise = (value: unknown): value is Promise<unknown> =>
	attempt(() => value instanceof Promise, false);

/** Runs `fn` as the user `read` gives. A `read` that throws or rejects is nobody; `fn`'s result is untouched. */
export async function asUser<T>(
	client: Fita,
	read: (() => unknown) | undefined,
	fn: () => T | Promise<T>
): Promise<T> {
	if (!read) return fn();
	const first = attempt(read, undefined);
	if (isPromise(first)) {
		const id = idOf(await first.catch(() => undefined));
		return id ? client.withUser(id, fn) : fn();
	}
	const id = idOf(first);
	if (id) return client.withUser(id, fn);
	const internal = attempt(() => internalOf(client), undefined);
	// an older copy of the package, without it: the request runs as nobody, as before
	if (!internal?.userLater) return fn();
	return internal.userLater(() => idOf(attempt(read, undefined)), fn);
}
