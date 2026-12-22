/**
 * `@fita-sh/edge`: the Fita SDK for edge runtimes (Cloudflare Workers, Vercel Edge, Deno Deploy, Bun), with `fetch`
 * only. The package's client is `fita`; `withFita` wraps a worker's handlers with it.
 */

import { createFita, type EdgeFita } from './client.ts';
import type { EdgeOptions } from './config.ts';
import { withFita as wrap } from './worker.ts';

export { createFita } from './client.ts';
export type { EdgeFita, ErrorRequest, ExecutionContext, Fields, Traits } from './client.ts';
export type { EdgeOptions, SendItem } from './config.ts';

/** The package's client. */
export const fita: EdgeFita = createFita();

/** The worker's handlers with Fita around them (see worker.ts). */
export function withFita<Env, H extends Record<string, unknown>>(
	options: EdgeOptions | ((env: Env) => EdgeOptions),
	handler: H,
	client: EdgeFita = fita
): H {
	return wrap<Env, H>(options, handler, client);
}
