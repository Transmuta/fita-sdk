/**
 * `@fita-sh/node/next`: an error on the Next server (page, route, server action, middleware) becomes an error in
 * Fita, through `onRequestError` in `instrumentation.ts`. `@fita-sh/node` runs on Node, and not on Edge: load it
 * only when `NEXT_RUNTIME` is `nodejs`.
 *
 *   // instrumentation.ts
 *   import type { Instrumentation } from 'next'
 *
 *   export async function register() {
 *     if (process.env.NEXT_RUNTIME === 'nodejs') (await import('@fita-sh/node')).fita.init()
 *   }
 *
 *   export const onRequestError: Instrumentation.onRequestError = async (...args) => {
 *     if (process.env.NEXT_RUNTIME === 'nodejs')
 *       (await import('@fita-sh/node/next')).onRequestError(...args)
 *   }
 *
 * What goes is the error, the method and the path (without the query), and the route type. The headers stay in the
 * app.
 */

import type { Fita } from './types.ts';
import { internalOf } from './internal.ts';
import { fita } from './index.ts';
import { errorRequest } from './records.ts';

type Request = { path?: unknown; method?: unknown };
type Context = { routerKind?: unknown; routePath?: unknown; routeType?: unknown };

/** Next's `onRequestError` for a client (the package's, with no argument). */
export function fitaOnRequestError(
	client: Fita = fita
): (error: unknown, request: Request, context: Context) => void {
	return function onRequestError(error: unknown, request: Request, context: Context): void {
		try {
			const fields: Record<string, string> = {};
			for (const name of ['routerKind', 'routePath', 'routeType'] as const) {
				const value = context?.[name];
				if (typeof value === 'string') fields[name] = value;
			}
			// the route's path (`/orders/[id]`), never the address
			const route = typeof context?.routePath === 'string' ? context.routePath : undefined;
			internalOf(client)?.capture(
				error,
				'nextjs',
				errorRequest({ method: request?.method, path: route }),
				fields
			);
		} catch {
			// the integration never takes the app down
		}
	};
}

/** The `onRequestError` for `instrumentation.ts`. */
export const onRequestError: (error: unknown, request: Request, context: Context) => void =
	fitaOnRequestError();
