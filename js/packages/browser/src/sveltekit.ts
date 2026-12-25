/**
 * `@fita-sh/browser/sveltekit`: SvelteKit's client `handleError`, in the shape of `@sentry/sveltekit`'s
 * `handleErrorWithSentry`, and the browser's half of `@fita-sh/node/sveltekit`.
 *
 *   // src/hooks.client.ts
 *   import { fita } from '@fita-sh/browser'
 *   import { fitaHandleError } from '@fita-sh/browser/sveltekit'
 *
 *   fita.init({ key: 'fita_br_pub_…' })
 *   export const handleError = fitaHandleError(fita, yourHandleError)
 *
 * SvelteKit catches what breaks while navigating in the browser (a `load`, a page that throws) and only hands it to
 * this hook: it never escapes to the page, so the browser SDK alone never sees it. Here it goes once, as unhandled,
 * and only when SvelteKit didn't expect it: in SvelteKit 3, the `unknown` kind (the app's `error()` and the
 * framework's 404 are answers); in SvelteKit 2, a status of 500 or above. It carries the route id (`/orders/[id]`),
 * never the filled-in address. Then the app's `handleError` answers; without one, the error is written to the console,
 * as SvelteKit's own hook does. Nothing here imports SvelteKit, and nothing throws into the app but its own hook.
 */

import { svelteKitFailure } from '../../shared/src/frameworks.ts';
import { attempt } from '../../shared/src/safe.ts';
import { fita } from './index.ts';
import { internalOf } from './internal.ts';
import type { Fita } from './types.ts';

/** The parts of SvelteKit's `NavigationEvent` read here. */
export type SvelteKitNavigationEvent = {
	route?: { id?: string | null } | null;
	url?: URL;
	params?: Record<string, string>;
};

/** What the client `handleError` receives: SvelteKit 3's `{ kind, error, event }` or SvelteKit 2's `{ error, event, status }`. */
export type HandleClientErrorInput<E = SvelteKitNavigationEvent> = {
	error: unknown;
	event: E;
	kind?: 'app' | 'framework' | 'unknown';
	status?: number;
	message?: string;
};

/** Any client `handleError`: the app's own, typed by SvelteKit (`HandleClientError`), or none. */
// eslint-disable-next-line @typescript-eslint/no-explicit-any
type AnyHandleError = (input: any) => unknown;

/** What the app's hook takes, or SvelteKit's shapes when it takes nothing. */
type InputOf<H extends AnyHandleError> =
	Parameters<H> extends [infer I, ...unknown[]] ? I : HandleClientErrorInput;

/**
 * The client `handleError` hook: the unexpected error goes to Fita once, and the app's hook (if any) answers. It takes
 * the type of the app's hook (`HandleClientError`, with the app's `App.Error`), as `@sentry/sveltekit` does.
 */
export function fitaHandleError<
	H extends AnyHandleError = (input: HandleClientErrorInput) => undefined
>(client: Fita = fita, handleError?: H): (input: InputOf<H>) => Promise<Awaited<ReturnType<H>>> {
	return async function fitaHandleError(given: InputOf<H>): Promise<Awaited<ReturnType<H>>> {
		const input = given as HandleClientErrorInput;
		const failure = attempt(() => svelteKitFailure(input), false);
		attempt(() => {
			if (!failure) return;
			const route = (input.event as SvelteKitNavigationEvent | undefined)?.route?.id;
			internalOf(client)?.capture(
				input.error,
				'sveltekit',
				typeof route === 'string' && route ? route : undefined
			);
		}, undefined);
		if (handleError) return (await handleError(input)) as Awaited<ReturnType<H>>;
		// SvelteKit's own client hook, which this one takes the place of
		if (failure) attempt(() => console.error(input.error), undefined);
		return undefined as Awaited<ReturnType<H>>;
	};
}
