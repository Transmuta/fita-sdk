/**
 * The way into the client for the integrations (`@fita-sh/node/express`, `/pino`…). They send what the public API
 * doesn't allow: which logger the log came from, and which framework caught the error. It goes under a symbol, and
 * not in an exported function, because each integration is a separate file of the package and only gets the app's
 * `fita`.
 */

import type { Fields, Level } from './types.ts';

/** The method and path of the request the error happened in. */
export type ErrorRequest = { method?: string | undefined; path?: string | undefined };

/** Not part of the contract, and nothing here throws. */
export type Internal = {
	/** A log that came from one of the app's loggers (`origin`: `pino`, `winston`, `bunyan`). */
	log(level: Level, message: unknown, fields: Fields | undefined, origin: string): void;
	/** The error the framework answered with 500: only once, with the request's user and flags. */
	capture(
		error: unknown,
		mechanism: string,
		request?: ErrorRequest,
		fields?: Fields
	): string | undefined;
	/** Runs `fn` in a request context of its own (a function handler's invocation); added in 0.3. */
	request?<T>(fn: () => T): T;
	/** Sends what is queued and waits up to `timeoutMs`, holding the process; added in 0.3. */
	flush?(timeoutMs: number): Promise<boolean>;
};

export const INTERNAL: unique symbol = Symbol.for('fita.sh/node/internal') as never;

/** A client's `Internal`, or `undefined` (another object, or another version of the package). */
export function internalOf(client: unknown): Internal | undefined {
	if (!client || typeof client !== 'object') return undefined;
	const value = (client as Record<symbol, unknown>)[INTERNAL];
	return value && typeof value === 'object' ? (value as Internal) : undefined;
}
