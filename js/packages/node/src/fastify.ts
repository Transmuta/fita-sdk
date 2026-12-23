/**
 * `@fita-sh/node/fastify`: an error Fastify answers with 500 becomes an error in Fita, only once.
 *
 *   import { fitaFastify } from '@fita-sh/node/fastify'
 *
 *   await app.register(fitaFastify())
 *
 * It is a plugin that applies to the whole app (like those from `fastify-plugin`) and only adds two hooks:
 * `onRequest`, which notes the route for the metrics, and `onError`, which Fastify calls after the error handler,
 * with the response already decided: the app's status, response and error handler stay as they were. It doesn't
 * import Fastify.
 */

import type { Fita } from './types.ts';
import { fita } from './index.ts';
import { captureServerError, statusOf } from './records.ts';
import { setRoute } from './requests.ts';

type Request = {
	method?: unknown;
	url?: unknown;
	raw?: unknown;
	routeOptions?: { url?: unknown };
};
type Reply = { statusCode?: unknown };
type Instance = {
	addHook(
		name: 'onError',
		hook: (request: Request, reply: Reply, error: unknown, done: () => void) => void
	): unknown;
	addHook(
		name: 'onRequest',
		hook: (request: Request, reply: Reply, done: () => void) => void
	): unknown;
};
type Plugin = ((instance: Instance, options: unknown, done: () => void) => void) &
	Record<symbol, unknown>;

/** The Fastify plugin that sends the 500 to Fita. */
export function fitaFastify(client: Fita = fita): Plugin {
	const plugin = function fitaFastify(instance: Instance, _options: unknown, done: () => void) {
		// the route (`/orders/:id`), so the request duration can be split by it
		instance.addHook('onRequest', (request, _reply, next) => {
			setRoute(request?.raw, request?.routeOptions?.url);
			next();
		});
		instance.addHook('onError', (request, reply, error, next) => {
			const status =
				typeof reply?.statusCode === 'number' && reply.statusCode >= 400
					? reply.statusCode
					: statusOf(error);
			// the route (`/orders/:id`), never the address
			const route = request?.routeOptions?.url;
			captureServerError(client, error, status, 'fastify', {
				method: request?.method,
				path: typeof route === 'string' ? route : undefined
			});
			next();
		});
		done();
	} as Plugin;
	// what `fastify-plugin` does: the hook applies to the whole app, and not only inside the plugin
	plugin[Symbol.for('skip-override')] = true;
	plugin[Symbol.for('fastify.display-name')] = '@fita-sh/node/fastify';
	return plugin;
}
