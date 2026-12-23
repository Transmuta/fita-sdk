/**
 * `@fita-sh/node/koa`: an error Koa answers with 500 becomes an error in Fita, only once.
 *
 *   import { fitaKoa } from '@fita-sh/node/koa'
 *
 *   app.use(fitaKoa()) // the first middleware, to see the errors of all the others
 *
 * It only watches: it sends errors with status 500 or above and throws the same error again, for Koa (or the app's
 * error middleware) to answer as it would. It doesn't listen to `app.on('error')`: with a listener there, Koa
 * would stop writing the error to the console. It doesn't import Koa.
 */

import type { Fita } from './types.ts';
import { fita } from './index.ts';
import { captureServerError, statusOf } from './records.ts';
import { setRoute } from './requests.ts';

type Context = { method?: unknown; path?: unknown; req?: unknown; _matchedRoute?: unknown };

/** The Koa middleware that sends the 500 to Fita and gives the error back intact. */
export function fitaKoa(
	client: Fita = fita
): (ctx: Context, next: () => Promise<unknown>) => Promise<void> {
	return async function fitaKoa(ctx: Context, next: () => Promise<unknown>): Promise<void> {
		try {
			await next();
		} catch (error) {
			// the route @koa/router found, never the address; without a router, no path goes
			captureServerError(client, error, statusOf(error), 'koa', {
				method: ctx?.method,
				path: typeof ctx?._matchedRoute === 'string' ? ctx._matchedRoute : undefined
			});
			throw error;
		} finally {
			// the route @koa/router found (`/orders/:id`), for the request duration
			setRoute(ctx?.req, ctx?._matchedRoute);
		}
	};
}
