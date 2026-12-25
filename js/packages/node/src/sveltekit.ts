/**
 * `@fita-sh/node/sveltekit`: the two server hooks of SvelteKit, in the shape of `@sentry/sveltekit`'s `sentryHandle`
 * and `handleErrorWithSentry`.
 *
 *   // src/hooks.server.ts
 *   import { sequence } from '@sveltejs/kit/hooks'
 *   import { fita } from '@fita-sh/node'
 *   import { fitaHandle, fitaHandleError } from '@fita-sh/node/sveltekit'
 *
 *   fita.init({ service: 'web' })
 *   export const handle = sequence(fitaHandle(fita, { user: (event) => event.locals.user?.id }), yourHandle)
 *   export const handleError = fitaHandleError(fita, yourHandleError)
 *
 * - `handle` names the request by its route id (`/orders/[id]`, the same `http.route` SvelteKit's own OpenTelemetry
 *   spans carry) in the request duration, through the Node request adapter-node puts in `event.platform.req`; and, with
 *   `user`, runs the request as that user (`withUser`): the logs, errors, events and flags inside carry them. It goes
 *   first in `sequence`, as `sentryHandle` does: `user` is read when the request first needs the user, so it sees what
 *   the app's own `handle` puts in `locals` after it.
 * - `handleError` sends the error SvelteKit didn't expect, once: in SvelteKit 3, the `unknown` kind (the app's
 *   `error()`, the framework's 404 and a validation failure are answers, not failures); in SvelteKit 2, a status of 500
 *   or above. It goes with the method and the route id (`/orders/[id]`), never the filled-in path. Then it calls the app's
 *   `handleError` and returns what it returns; without one, it prints the error's stack, as SvelteKit's own hook does.
 *
 * Traces come from SvelteKit itself (`kit.experimental.tracing.server`, with `@fita-sh/node-tracing`), which already
 * names its spans by the route. Nothing here imports SvelteKit: the shapes are read as they come, and nothing throws
 * into the app, except the app's own `handleError` and `resolve`.
 */

import { svelteKitFailure } from '../../shared/src/frameworks.ts';
import type { Fita } from './types.ts';
import { fita } from './index.ts';
import { internalOf } from './internal.ts';
import { asUser } from './request-user.ts';
import { setRoute } from './requests.ts';

declare global {
	/** SvelteKit's own namespace (`src/app.d.ts`), merged with the app's: the `locals` the `user` option reads. */
	// eslint-disable-next-line @typescript-eslint/no-namespace
	namespace App {
		// eslint-disable-next-line @typescript-eslint/no-empty-object-type
		interface Locals {}
	}
}

/**
 * The parts of SvelteKit's `RequestEvent` read here. SvelteKit's own type (with the app's `App.Locals`) fits it, and the
 * hooks are typed by it wherever SvelteKit gives them their type (in `sequence`, or as `Handle`).
 */
export type SvelteKitEvent = {
	route?: { id?: string | null } | null;
	url?: URL;
	request?: Request;
	platform?: unknown;
};

// A method's parameter is compared both ways: SvelteKit's `resolve`, which takes its own `RequestEvent`, fits this one
type Resolve<E> = {
	resolve(event: E, options?: never): Response | Promise<Response>;
}['resolve'];
type HandleInput<E> = { event: E; resolve: Resolve<E> };

/** What `handleError` receives: SvelteKit 3's `{ kind, error, event }` or SvelteKit 2's `{ error, event, status }`. */
export type HandleErrorInput<E = SvelteKitEvent> = {
	error: unknown;
	event: E;
	kind?: 'app' | 'framework' | 'validation' | 'unknown';
	status?: number;
	message?: string;
};

/** The id of the request's user: a value, nobody (`null`, `undefined`), or a promise of one. */
type UserId = string | number | null | undefined;

export type HandleOptions<E extends SvelteKitEvent = SvelteKitEvent> = {
	/**
	 * The logged-in user's id (`event.locals.user?.id`): the request runs as them. Read when the request first needs
	 * it (a log, an error, an event, a flag) and once more at its end, so it sees what your own `handle` puts in
	 * `locals` after this one. A promise is awaited before the request goes on: then read the session from the request
	 * itself (the cookie), not from `locals`. Without it, as nobody.
	 */
	user?: ((event: E) => UserId | Promise<UserId>) | undefined;
};

const read = <T>(fn: () => T): T | undefined => {
	try {
		return fn();
	} catch {
		return undefined;
	}
};

/** The `handle` hook: the route on the request duration, and the request as the app's user. */
export function fitaHandle<E extends SvelteKitEvent = SvelteKitEvent & { locals: App.Locals }>(
	client: Fita = fita,
	options: HandleOptions<E> = {}
): (input: HandleInput<E>) => Promise<Response> {
	return async function fitaHandle({ event, resolve }: HandleInput<E>): Promise<Response> {
		read(() => {
			const route = event?.route?.id;
			if (typeof route === 'string')
				setRoute((event.platform as { req?: unknown } | undefined)?.req, route);
		});
		const user = options.user;
		return asUser(client, user && (() => user(event)), () => resolve(event));
	};
}

/** What SvelteKit's own `handleError` prints, for the app that has none: the stack of each error in the chain. */
function print(error: unknown): void {
	for (let e = error, i = 0; e instanceof Error && i < 10; e = e.cause, i++)
		if (e.stack) console.error(e.stack);
}

/** Any `handleError`: the app's own, typed by SvelteKit (`HandleServerError`), or none. */
// eslint-disable-next-line @typescript-eslint/no-explicit-any
type AnyHandleError = (input: any) => unknown;

/** What the app's hook takes, or SvelteKit's shapes when it takes nothing. */
type InputOf<H extends AnyHandleError> =
	Parameters<H> extends [infer I, ...unknown[]] ? I : HandleErrorInput;

/**
 * The `handleError` hook: the unexpected error goes to Fita once, and the app's hook (if any) answers. It takes the
 * type of the app's hook (`HandleServerError`, with the app's `App.Error`), as `@sentry/sveltekit` does.
 */
export function fitaHandleError<H extends AnyHandleError = (input: HandleErrorInput) => undefined>(
	client: Fita = fita,
	handleError?: H
): (input: InputOf<H>) => Promise<Awaited<ReturnType<H>>> {
	return async function fitaHandleError(given: InputOf<H>): Promise<Awaited<ReturnType<H>>> {
		const input = given as HandleErrorInput;
		const failure = read(() => svelteKitFailure(input)) === true;
		read(() => {
			if (!failure) return;
			const event = input.event as SvelteKitEvent | undefined;
			internalOf(client)?.capture(input.error, 'sveltekit', {
				method: read(() => event?.request?.method),
				// the route id (`/reset/[token]`), never the filled-in path: a segment can carry a token or an email.
				// Without a route, no path goes
				path: read(() => event?.route?.id ?? undefined)
			});
		});
		if (handleError) return (await handleError(input)) as Awaited<ReturnType<H>>;
		if (failure) read(() => print(input.error));
		return undefined as Awaited<ReturnType<H>>;
	};
}
