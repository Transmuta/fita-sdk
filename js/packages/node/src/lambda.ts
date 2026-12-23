/**
 * Function handlers (AWS Lambda, and any platform that freezes the process between calls):
 *
 *   import { fita } from '@fita-sh/node'
 *   import { wrapHandler } from '@fita-sh/node/lambda'
 *
 *   fita.init({ service: 'billing' })
 *   export const handler = wrapHandler(async (event, context) => { … })
 *
 * The process can be frozen as soon as the handler's promise resolves, with the queue still in memory: the wrapped
 * handler waits up to 2 s for what the invocation sent to reach Fita before it answers. Each invocation is a request
 * of its own (its logs and steps go with its error, contract/breadcrumbs.json), and an error that escapes goes as
 * unhandled (`aws-lambda`) and is thrown again, as if Fita weren't there. Only handlers that return a promise (or a
 * value): the callback style is gone from Node 24's runtime.
 */

import type { Fita } from './types.ts';
import { fita } from './index.ts';
import { internalOf } from './internal.ts';

const FLUSH_MS = 2000;

/** The handler with Fita around it. `client` is the package's `fita` unless another is given. */
export function wrapHandler<A extends unknown[], R>(
	handler: (...args: A) => R | Promise<R>,
	client: Fita = fita
): (...args: A) => Promise<R> {
	if (typeof handler !== 'function') return handler;
	return async function fitaHandler(...args: A): Promise<R> {
		const internal = internalOf(client);
		const run = async (): Promise<R> => {
			try {
				return await handler(...args);
			} catch (error) {
				internal?.capture(error, 'aws-lambda');
				throw error;
			} finally {
				await (internal?.flush?.(FLUSH_MS) ?? client.flush(FLUSH_MS)).catch(() => false);
			}
		};
		return internal?.request ? internal.request(run) : run();
	};
}
