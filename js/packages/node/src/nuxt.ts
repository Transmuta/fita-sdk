/**
 * `@fita-sh/node/nuxt`: a Nitro plugin, for the server of a Nuxt app (or any app on Nitro 2), in the shape of what
 * `@sentry/nuxt` puts in the server: the error hook, the route on the response and the request wrapped.
 *
 *   // server/plugins/fita.ts
 *   import { fita } from '@fita-sh/node'
 *   import { fitaNitro } from '@fita-sh/node/nuxt'
 *
 *   fita.init({ service: 'web' })
 *   export default defineNitroPlugin((nitroApp) =>
 *     fitaNitro(fita, nitroApp, { user: async (event) => (await getUserSession(event)).user?.id })
 *   )
 *
 * - The error Nitro caught goes to Fita once, unless it is an answer the app chose (a 3xx or 4xx it threw with
 *   `createError`), with the method and the matched route (`/api/orders/:id`), never the filled-in path. An error h3
 *   wrapped goes as the app threw it.
 * - The request is named by the matched route in the request duration. The pages, which Nitro serves from a single
 *   catch-all route (`/**`), go with the page's route when the app also has `fitaNuxtPage` (in `plugins/fita.server.ts`),
 *   and without one otherwise.
 * - With `user`, the request runs as that user (`withUser`): its logs, errors, events and flags carry them. A promise
 *   is awaited before the app's server middleware, so it reads the session from the request itself (`getUserSession`
 *   is nuxt-auth-utils'); a value not there yet is read again when the request needs the user, so it also sees what
 *   the app's middleware puts in `event.context`.
 *
 * Nothing here imports Nitro, h3 or Nuxt: the shapes are read as they come, and nothing throws into the app, except
 * the app's own handlers.
 */

import { httpAnswer, unwrapHttp } from '../../shared/src/frameworks.ts';
import { attempt, isObject } from '../../shared/src/safe.ts';
import { internalOf } from './internal.ts';
import { asUser } from './request-user.ts';
import { setRoute } from './requests.ts';
import type { Fita } from './types.ts';

/** The parts of h3's event read here (h3 1, and h3 2 where it differs). */
export type H3Event = {
	method?: string | undefined;
	/** h3's `H3EventContext`, which has no symbol keys of its own: `fitaNuxtPage` adds one. */
	context?: object;
	node?: { req?: unknown };
	req?: { method?: string | undefined };
	runtime?: { node?: { req?: unknown } };
};

// A method's parameter is compared both ways: h3's handler, which takes h3's own `H3Event`, fits this one
type Handler = { handle(event: H3Event): unknown }['handle'];
type Hooks = { hook(name: string, fn: (...args: never[]) => unknown): unknown };

/** The parts of the Nitro app read here: the hooks, and the h3 app (Nitro 2) whose handler runs each request. */
export type NitroApp = { hooks?: Hooks; h3App?: { handler?: Handler } };

/** The event the app's Nitro gives its handlers (h3's `H3Event`), for the `user` option to read with its own types. */
export type EventOf<A> = A extends { h3App?: { handler?: (event: infer V) => unknown } }
	? V extends H3Event
		? V
		: H3Event
	: H3Event;

/** The id of the request's user: a value, nobody (`null`, `undefined`), or a promise of one. */
type UserId = string | number | null | undefined;

export type NitroOptions<E extends H3Event = H3Event> = {
	/**
	 * The logged-in user's id: the request runs as them. A promise is awaited before the request goes on, and before
	 * the app's middleware, so it reads the session from the request itself (the cookie, `getUserSession` of
	 * nuxt-auth-utils). A value that isn't there yet is read again when the request first needs it (a log, an error,
	 * an event, a flag), so it also sees what the app's middleware puts in `event.context`. Without it, as nobody.
	 */
	user?: ((event: E) => UserId | Promise<UserId>) | undefined;
};

/** Where `fitaNuxtPage` leaves the page's route, on the event's context. */
export const PAGE_ROUTE: unique symbol = Symbol.for('fita.sh/node/nuxt/page') as never;

const read = <T>(fn: () => T): T | undefined => attempt(fn, undefined);

/** The Node request (`IncomingMessage`) under the event: h3 1's `event.node.req`, h3 2's `event.runtime.node.req`. */
const nodeRequest = (event: H3Event | undefined): unknown =>
	read(() => event?.node?.req ?? event?.runtime?.node?.req);

/** The route's template: the page's, from `fitaNuxtPage`, or the one the router matched, never the catch-all. */
function routeOf(event: H3Event | undefined): string | undefined {
	return read(() => {
		const context = event?.context as Record<string | symbol, unknown> | undefined;
		const page = context?.[PAGE_ROUTE];
		if (typeof page === 'string' && page) return page;
		const matched = context?.['matchedRoute'] as { path?: unknown; route?: unknown } | undefined;
		const path = matched?.path ?? matched?.route;
		return typeof path === 'string' && path && !path.includes('**') ? path : undefined;
	});
}

/** The parts of the Nuxt app (`nuxtApp`) read by `fitaNuxtPage`, on the server. */
export type NuxtAppServer = {
	ssrContext?: { event?: H3Event } | undefined;
	$router?: {
		currentRoute?: { value?: { matched?: { path?: unknown }[] } };
		afterEach?(fn: () => void): unknown;
	};
	hook?(name: string, fn: () => void): unknown;
};

/**
 * A Nuxt plugin's body, for the server (`plugins/fita.server.ts`:
 * `export default defineNuxtPlugin((nuxtApp) => { fitaNuxtPage(nuxtApp) })`): it tells `fitaNitro` the page's route
 * (`/orders/:id`, from the page's file), which Nitro alone only knows as its catch-all.
 */
export function fitaNuxtPage(nuxtApp: NuxtAppServer): void {
	const note = (): void =>
		void read(() => {
			const context = nuxtApp.ssrContext?.event?.context as
				Record<string | symbol, unknown> | undefined;
			const path = nuxtApp.$router?.currentRoute?.value?.matched?.at(-1)?.path;
			// vue-router's `:id()` is `:id` with no pattern of its own
			if (context && typeof path === 'string' && path)
				context[PAGE_ROUTE] = path.replace(/\(\)/g, '');
		});
	note();
	read(() => nuxtApp.$router?.afterEach?.(note));
	read(() => nuxtApp.hook?.('app:rendered', note));
}

/** The Nitro plugin's body: the error hook, the route on the response, and the request as the user. */
export function fitaNitro<A extends NitroApp>(
	client: Fita,
	nitroApp: A,
	options: NitroOptions<EventOf<A>> = {}
): void {
	const hooks = read(() => nitroApp?.hooks);
	read(() =>
		hooks?.hook('error', (error: unknown, context?: { event?: H3Event }) => {
			const event = read(() => context?.event);
			// Nuxt's error page answers by itself, and Nitro then skips `beforeResponse`: the route goes from here
			read(() => setRoute(nodeRequest(event), routeOf(event)));
			read(() => {
				if (httpAnswer(error)) return;
				// without an event, the error is the process's (Nitro traps the uncaught ones): the SDK's own
				// handler already sends those, and the same error goes once
				internalOf(client)?.capture(unwrapHttp(error), 'nuxt', {
					method: read(() => event?.method ?? event?.req?.method),
					path: routeOf(event)
				});
			});
		})
	);
	read(() =>
		hooks?.hook('beforeResponse', (event: H3Event) => {
			read(() => setRoute(nodeRequest(event), routeOf(event)));
		})
	);
	const user = options.user;
	const h3App = read(() => nitroApp?.h3App);
	const inner = read(() => h3App?.handler);
	if (!user || !h3App || typeof inner !== 'function') return;
	read(() => {
		h3App.handler = function fitaHandler(event: H3Event): Promise<unknown> {
			return asUser(
				client,
				() => user(event as EventOf<A>),
				() => inner(event)
			);
		};
		// what h3 keeps on the handler (the resolver, the websocket) stays
		if (isObject(inner)) Object.assign(h3App.handler, inner);
	});
}
