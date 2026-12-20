/**
 * Whose the current request is (`withUser`): the user and the variants they got, through Node's `AsyncLocalStorage`,
 * so the logs, errors, events and flags inside carry them on their own.
 */

import { AsyncLocalStorage } from 'node:async_hooks';

import { attempt, isObject } from '../../shared/src/safe.ts';
import type { SpanRef } from '../../shared/src/tracing-link.ts';
import { traced } from './bridge.ts';
import type { Traits } from './types.ts';

export type Scope = { user: { id: string } & Traits; flags: Record<string, string> };

/** What is attached to an error that came out of a `withUser`: the user, the flags and the span it came from. */
export type ErrorContext = { scope: Scope; span: SpanRef | undefined };

const isPromise = (value: unknown): value is Promise<unknown> =>
	attempt(() => value instanceof Promise, false);

export type Scopes = {
	/** The current user, or `undefined` outside a `withUser`. */
	current(): Scope | undefined;
	/** Runs `fn` as user `id`, and returns whatever it returns (or throws). */
	run<T>(id: string, fn: () => T): T;
	/** Whose the error was, when it came out of a `withUser`. */
	contextOf(error: object): ErrorContext | undefined;
};

export function createScopes(): Scopes {
	const storage = new AsyncLocalStorage<Scope>();
	const contexts = new WeakMap<object, ErrorContext>();

	/** Keeps the user and the span of an error that leaves a `withUser`, for whoever catches it outside. */
	function remember(error: unknown, scope: Scope): void {
		if (!isObject(error) || contexts.has(error)) return;
		contexts.set(error, { scope, span: traced((t) => t.current()) });
	}

	return {
		current: () => storage.getStore(),
		contextOf: (error) => contexts.get(error),
		run<T>(id: string, fn: () => T): T {
			const scope: Scope = { user: { id }, flags: {} };
			return storage.run(scope, () => {
				traced((t) => t.onUser(id));
				// An error that leaves here carries the user and the flags with it: the framework's error handler
				// runs outside `withUser`, and it is the one that sends the 500. The returned promise is another one,
				// with the same result: the app's stays unhandled if the app doesn't handle it.
				let result: T;
				try {
					result = fn();
				} catch (error) {
					remember(error, scope);
					throw error;
				}
				if (isPromise(result))
					return result.then(undefined, (error: unknown) => {
						remember(error, scope);
						throw error;
					}) as T;
				return result;
			});
		}
	};
}
