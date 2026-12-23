/**
 * `@fita-sh/node/express`: an error Express answers with 500 becomes an error in Fita, only once.
 *
 *   import { fitaErrorHandler } from '@fita-sh/node/express'
 *
 *   app.get('/order', …)                // the routes first
 *   app.use(fitaErrorHandler())         // after them, before the app's error handler
 *   app.use((err, req, res, next) => …) // the app's one still decides the response
 *
 * It only watches: it sends errors with status 500 or above (a 4xx is the client's, not the app's) and passes the
 * error on, intact, to the next handler (the app's or Express's). The user and the flags are those of the
 * `withUser` the error came from. It doesn't import Express: it works with 4 and 5.
 */

import type { Fita } from './types.ts';
import { fita } from './index.ts';
import { captureServerError, statusOf } from './records.ts';
import { routeOfRequest } from './requests.ts';

type Request = { method?: unknown; originalUrl?: unknown; url?: unknown };
type Next = (error?: unknown) => void;

/** The Express error handler that sends the 500 to Fita and moves on. */
export function fitaErrorHandler(
	client: Fita = fita
): (error: unknown, req: Request, res: unknown, next: Next) => void {
	// the four arguments are what tells Express this handles errors
	return function fitaErrorHandler(error: unknown, req: Request, _res: unknown, next: Next): void {
		// the route's template, never the address: a segment can carry a token or an email
		captureServerError(client, error, statusOf(error), 'express', {
			method: req?.method,
			path: routeOfRequest(req)
		});
		next(error);
	};
}
