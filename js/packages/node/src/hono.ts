/**
 * `@fita-sh/node/hono`: an error Hono answers with 500 becomes an error in Fita, only once.
 *
 *   import { fitaHono } from '@fita-sh/node/hono'
 *
 *   app.use(fitaHono()) // before the routes
 *
 * It only watches: after the route, if Hono set an error in `c.error` and answered 500 or above, it sends the
 * error. The app's `onError` (or Hono's) keeps answering as always. It doesn't import Hono.
 */

import type { Fita } from './types.ts';
import { fita } from './index.ts';
import { captureServerError, statusOf } from './records.ts';
import { setRoute } from './requests.ts';

type Context = {
	error?: unknown;
	res?: { status?: unknown } | undefined;
	req?: { method?: unknown; path?: unknown; matchedRoutes?: unknown };
	// `@hono/node-server` puts the Node request here
	env?: unknown;
};

export type HonoOptions = {
	/**
	 * The `routePath` from `hono/route`, so the request duration can be split by route and an error carries the route
	 * (`/orders/:id`). Only Hono 5 needs it: 4 gives it in the request itself. Without it, in Hono 5, errors go without
	 * the path: the filled-in address can carry a token or an email.
	 */
	routePath?: ((c: never, index?: number) => string) | undefined;
};

// the last route that matched is the app's; `*` belongs to a middleware, when no route matched
function routeOf(c: Context, options: HonoOptions): string | undefined {
	const route = options.routePath
		? options.routePath(c as never, -1)
		: (c?.req?.matchedRoutes as { path?: unknown }[] | undefined)?.at(-1)?.path;
	return typeof route === 'string' && route !== '*' && route !== '/*' ? route : undefined;
}

/** The Hono middleware that sends the 500 to Fita. */
export function fitaHono(
	client: Fita = fita,
	options: HonoOptions = {}
): (c: Context, next: () => Promise<void>) => Promise<void> {
	return async function fitaHono(c: Context, next: () => Promise<void>): Promise<void> {
		await next();
		try {
			setRoute((c?.env as { incoming?: unknown } | undefined)?.incoming, routeOf(c, options));
		} catch {
			// without the route, the duration goes without it
		}
		const error = c?.error;
		if (!error) return;
		const status = typeof c.res?.status === 'number' ? c.res.status : statusOf(error);
		// the route, never the address: a segment can carry a token or an email
		let route: string | undefined;
		try {
			route = routeOf(c, options);
		} catch {
			// without the route, no path goes
		}
		captureServerError(client, error, status, 'hono', { method: c.req?.method, path: route });
	};
}
