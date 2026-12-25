/**
 * Whose the current request is (`withUser`), and what goes with everything inside it (`withFields`), through Node's
 * `AsyncLocalStorage`, so the logs, errors, events and flags inside carry them on their own.
 *
 * Two stores, because they open in different places:
 *   - **the user** (`withUser`): the user and the variants they got;
 *   - **the request's context**: the fields of `withFields` and the breadcrumb trail (contract/breadcrumbs.json). It
 *     opens on its own for each request the HTTP server receives, and in a `withUser`, a `withFields` or a wrapped
 *     function handler. The trail belongs to the request, never to the process: one shared by everything would put
 *     one user's steps on another user's error.
 */

import { AsyncLocalStorage } from 'node:async_hooks';

import { attempt, isObject, readFields } from '../../shared/src/safe.ts';
import type { SpanRef } from '../../shared/src/tracing-link.ts';
import { Trail } from '../../shared/src/trail.ts';
import { traced } from './bridge.ts';
import type { Fields, Traits } from './types.ts';

export type Scope = { user: { id: string } & Traits; flags: Record<string, string> };

/**
 * A request whose user isn't known yet when it starts: a framework hook that runs before the app's own (SvelteKit's
 * `sequence`, Nitro's middleware) only gets the user once the app's code has read the session. It is read again
 * whenever the request needs it (a log, an error, an event, a flag), until it comes, as Sentry's `setUser` in a later
 * hook still reaches the request's scope.
 */
type Pending = { read: () => string | undefined; scope: Scope | undefined };

/** The request's context: the fields of every `withFields` around, and the breadcrumbs. */
export type Context = {
	fields: Fields;
	trail: Trail;
	/** The device the request came from (contract/devices.json), for the flag rules by device. */
	device?: string | undefined;
	/** The Node request, for the route a framework leaves on it (the page of an event tracked inside). */
	request?: object | undefined;
};

/** What is attached to an error that came out of a scope: the user, the context and the span it came from. */
export type ErrorContext = {
	scope: Scope | undefined;
	context: Context | undefined;
	span: SpanRef | undefined;
};

/** How many steps a request keeps (contract/breadcrumbs.json, `max`). */
export const MAX_CRUMBS = 50;

const isPromise = (value: unknown): value is Promise<unknown> =>
	attempt(() => value instanceof Promise, false);

const freshContext = (fields: Fields = {}): Context => ({ fields, trail: new Trail(MAX_CRUMBS) });

export type Scopes = {
	/** The current user, or `undefined` outside a `withUser`. */
	current(): Scope | undefined;
	/** The current request's context, or `undefined` outside one. */
	context(): Context | undefined;
	/** Runs `fn` as user `id`, and returns whatever it returns (or throws). */
	run<T>(id: string, traits: Traits, fn: () => T): T;
	/**
	 * Runs `fn` as the user `read` gives, read when something inside needs it and once more at the end (for the
	 * request's span), until it gives one. `read` must not throw.
	 */
	runLater<T>(read: () => string | undefined, fn: () => T): T;
	/** Runs `fn` with `fields` added to the context's (the inner ones win). */
	withFields<T>(fields: Fields, fn: () => T): T;
	/** Runs `fn` in a context of its own (a function handler's invocation). */
	request<T>(fn: () => T): T;
	/** Opens a context for the rest of what runs from here (the HTTP server's request, before the app sees it). */
	enterRequest(device?: string, request?: object): void;
	/** Whose the error was, when it came out of a scope. */
	contextOf(error: object): ErrorContext | undefined;
};

export function createScopes(): Scopes {
	const users = new AsyncLocalStorage<Scope | Pending>();
	const contexts = new AsyncLocalStorage<Context>();
	const errors = new WeakMap<object, ErrorContext>();

	/** The user of a pending request, once its app has said who it is. */
	function settle(pending: Pending): Scope | undefined {
		if (pending.scope) return pending.scope;
		const id = pending.read();
		if (!id) return undefined;
		pending.scope = { user: { id }, flags: {} };
		traced((t) => t.onUser(id));
		return pending.scope;
	}

	function current(): Scope | undefined {
		const store = users.getStore();
		return store && 'read' in store ? settle(store) : store;
	}

	/** Keeps the user, the context and the span of an error that leaves a scope, for whoever catches it outside. */
	function remember(error: unknown): void {
		if (!isObject(error) || errors.has(error)) return;
		errors.set(error, {
			scope: current(),
			context: contexts.getStore(),
			span: traced((t) => t.current())
		});
	}

	/**
	 * Runs `fn`, and an error that leaves it carries what was around it: the framework's error handler runs outside,
	 * and it is the one that sends the 500. The returned promise is another one, with the same result: the app's stays
	 * unhandled if the app doesn't handle it.
	 */
	function keeping<T>(fn: () => T): T {
		let result: T;
		try {
			result = fn();
		} catch (error) {
			remember(error);
			throw error;
		}
		if (isPromise(result))
			return result.then(undefined, (error: unknown) => {
				remember(error);
				throw error;
			}) as T;
		return result;
	}

	return {
		current,
		context: () => contexts.getStore(),
		contextOf: (error) => errors.get(error),
		run<T>(id: string, traits: Traits, fn: () => T): T {
			const scope: Scope = { user: { ...traits, id }, flags: {} };
			const run = () =>
				users.run(scope, () => {
					traced((t) => t.onUser(id));
					return keeping(fn);
				});
			// a user outside any request (a job, a script) gets a context too, for the breadcrumbs
			return contexts.getStore() ? run() : contexts.run(freshContext(), run);
		},
		runLater<T>(read: () => string | undefined, fn: () => T): T {
			const pending: Pending = { read, scope: undefined };
			const run = () =>
				users.run(pending, () => {
					const result = keeping(fn);
					// the user known only at the end still goes on the request's span
					if (!isPromise(result)) {
						settle(pending);
						return result;
					}
					return result.finally(() => settle(pending)) as T;
				});
			return contexts.getStore() ? run() : contexts.run(freshContext(), run);
		},
		withFields<T>(fields: Fields, fn: () => T): T {
			const around = contexts.getStore();
			const added = isObject(fields) && !Array.isArray(fields) ? readFields(fields) : {};
			// the trail is the request's: a `withFields` inside one adds fields, and the steps stay together
			const inner: Context = {
				fields: { ...around?.fields, ...added },
				trail: around?.trail ?? new Trail(MAX_CRUMBS),
				device: around?.device,
				request: around?.request
			};
			return contexts.run(inner, () => keeping(fn));
		},
		request: <T>(fn: () => T): T => contexts.run(freshContext(), () => keeping(fn)),
		enterRequest: (device, request) => contexts.enterWith({ ...freshContext(), device, request })
	};
}
