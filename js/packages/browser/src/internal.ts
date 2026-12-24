/**
 * The way into the client for the framework integrations (`@fita-sh/browser/sveltekit`, `/nuxt`, `/next`). They send
 * what the public API doesn't allow: an error the framework caught before it could escape the page, as unhandled, with
 * which framework caught it and the route's template. It goes under a symbol, and not in an exported function, because
 * each integration is a separate file of the package and only gets the site's `fita`.
 */

/** Not part of the contract, and nothing here throws. */
export type Internal = {
	/**
	 * An error the framework caught (`mechanism`: `sveltekit`, `nuxt`, `nextjs`), sent once, as unhandled, like the
	 * one that escapes: it waits for Fita's answer, and goes only if the unhandled errors are on. It carries the
	 * route's template (`/orders/[id]`) in place of the page's address, where a segment can hold a token or an email;
	 * without a route, no address goes.
	 */
	capture(error: unknown, mechanism: string, route: string | undefined): void;
};

export const INTERNAL: unique symbol = Symbol.for('fita.sh/browser/internal') as never;

/** A client's `Internal`, or `undefined` (another object, or another version of the package). */
export function internalOf(client: unknown): Internal | undefined {
	if (!client || typeof client !== 'object') return undefined;
	const value = (client as Record<symbol, unknown>)[INTERNAL];
	return value && typeof value === 'object' ? (value as Internal) : undefined;
}
