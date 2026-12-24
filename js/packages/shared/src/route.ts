/**
 * The route a framework left on the Node request (`IncomingMessage`): the SDK's integrations write it there (SvelteKit,
 * Nuxt, Fastify, Koa, Hono), and `next start` keeps the route it matched there too. The request duration of
 * `@fita-sh/node` and the request's span of `@fita-sh/node-tracing` read it, each in its own package, through the same
 * symbols. Never throws.
 */

import { attempt, isObject } from './safe.ts';

/** The route the SDK's integration found out, attached to the Node request. */
export const ROUTE: unique symbol = Symbol.for('fita.sh/node/route') as never;

// `next start` keeps what it found out about a request on the Node request itself, under a symbol of its own, and the
// route it matched is there (`/orders/[id]`). It is Next's internal state, not an API: it is only read, and if Next
// stops keeping it, the route just doesn't go. Its own pages (`/_not-found`, `/_error`) aren't routes: an app's folder
// starting with `_` never is one.
const NEXT_META = Symbol.for('NextInternalRequestMeta');

type Meta = { match?: { definition?: { pathname?: unknown } } };

/** The route on the request, from the SDK's integration or from Next, or `undefined`. */
export function frameworkRoute(request: unknown): string | undefined {
	return attempt(() => {
		if (!isObject(request)) return undefined;
		const own = (request as { [ROUTE]?: unknown })[ROUTE];
		if (typeof own === 'string' && own) return own;
		const path = (request as { [NEXT_META]?: Meta })[NEXT_META]?.match?.definition?.pathname;
		return typeof path === 'string' && path.startsWith('/') && !path.startsWith('/_')
			? path
			: undefined;
	}, undefined);
}
