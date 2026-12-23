/**
 * `withFita`: the worker's handlers with Fita around them, in the shape of `@sentry/cloudflare`'s `withSentry`. On the
 * first call, the SDK starts with the options (from `env`, where Workers keep the secrets); each `fetch`, `scheduled`
 * and `queue` runs with a client bound to its `ctx`, so every send reaches Fita after the response; an error that
 * escapes goes as unhandled and is thrown again, as if Fita weren't there. It goes with the request's method, and not
 * its path, which can carry a token or an e-mail (`/reset/<token>`): a worker has no route template to send instead.
 * To send the route, catch the error and call `fita.captureError(error, fields, { method, path: '/orders/[id]' })`.
 *
 *   import { fita, withFita } from '@fita-sh/edge'
 *
 *   export default withFita((env) => ({ key: env.FITA_KEY, service: 'checkout-worker' }), {
 *     async fetch(request, env, ctx) {
 *       fita.info('order paid', { order: 88231 })
 *       return new Response('ok')
 *     }
 *   })
 */

import { captureUnhandled, type EdgeFita, type ExecutionContext } from './client.ts';
import type { EdgeOptions } from './config.ts';

type Handler<Env> = {
	fetch?: (request: Request, env: Env, ctx: ExecutionContext) => Response | Promise<Response>;
	scheduled?: (controller: unknown, env: Env, ctx: ExecutionContext) => unknown;
	queue?: (batch: unknown, env: Env, ctx: ExecutionContext) => unknown;
	[other: string]: unknown;
};

const FLUSH_MS = 10_000;

/** The worker's handlers, with Fita around each one. `client` is the package's `fita` unless another is given. */
export function withFita<Env, H extends object>(
	options: EdgeOptions | ((env: Env) => EdgeOptions),
	handler: H,
	client: EdgeFita
): H {
	let started = false;
	const start = (env: Env) => {
		if (started) return;
		started = true;
		try {
			client.init(typeof options === 'function' ? options(env) : options);
		} catch {
			// a defect here doesn't stop the worker
		}
	};

	async function around<T>(
		env: Env,
		ctx: ExecutionContext,
		mechanism: string,
		request: Request | undefined,
		run: () => T | Promise<T>
	): Promise<T> {
		start(env);
		try {
			return await run();
		} catch (error) {
			captureUnhandled(client.withExecutionContext(ctx), error, mechanism, {
				method: request?.method
			});
			throw error;
		} finally {
			try {
				ctx.waitUntil(client.flush(FLUSH_MS));
			} catch {
				// without `waitUntil`, what is in the queue goes with the next request
			}
		}
	}

	// a class (`export default class extends WorkerEntrypoint`): the runtime builds it with `ctx` and `env`, which the
	// handlers then read from the instance
	if (typeof handler === 'function') {
		const Base = handler as unknown as new (...args: unknown[]) => Handler<Env> & {
			env: Env;
			ctx: ExecutionContext;
		};
		return class extends Base {
			constructor(...args: unknown[]) {
				super(...args);
				for (const [name, mechanism] of HANDLERS) {
					const original = this[name];
					if (typeof original !== 'function') continue;
					const bound = (original as (...input: unknown[]) => unknown).bind(this);
					this[name] = ((...input: unknown[]) =>
						around(
							this.env,
							this.ctx,
							mechanism,
							name === 'fetch' ? (input[0] as Request) : undefined,
							() => bound(...input)
						)) as never;
				}
			}
		} as unknown as H;
	}

	// an object: the wrapped one inherits from it, so the methods of a class instance (and `this` in them) stay
	const source = handler as Handler<Env>;
	const wrapped = Object.create(source) as Handler<Env>;
	for (const [name, mechanism] of HANDLERS) {
		const original = source[name];
		if (typeof original !== 'function') continue;
		const bound = (original as (...input: unknown[]) => unknown).bind(source);
		wrapped[name] = ((input: unknown, env: Env, ctx: ExecutionContext) =>
			around(env, ctx, mechanism, name === 'fetch' ? (input as Request) : undefined, () =>
				bound(input, env, ctx)
			)) as never;
	}
	return wrapped as H;
}

const HANDLERS = [
	['fetch', 'cloudflare'],
	['scheduled', 'cloudflare.scheduled'],
	['queue', 'cloudflare.queue']
] as const;
