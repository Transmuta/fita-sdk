/**
 * What is stored in the site's `localStorage`. It may be full, forbidden by the browser or hold what other code put
 * there: reading returns `null`, writing does nothing, and nothing throws.
 */

export type Store = Pick<Storage, 'getItem' | 'setItem' | 'removeItem'>;

/** The `localStorage`, or `null` where the browser forbids it. */
export function localStore(): Store | null {
	try {
		return window.localStorage;
	} catch {
		return null;
	}
}

export function readJson(store: Store | null, key: string): unknown {
	try {
		return JSON.parse(store?.getItem(key) ?? 'null') as unknown;
	} catch {
		return null;
	}
}

export function writeJson(store: Store | null, key: string, value: unknown): void {
	try {
		store?.setItem(key, JSON.stringify(value));
	} catch {
		// full or blocked: carry on in this page only
	}
}

/** A random id of 16 letters and numbers, from the browser's cryptographic generator. */
export function randomId(): string {
	const bytes = new Uint8Array(16);
	crypto.getRandomValues(bytes);
	return Array.from(bytes, (b) => 'abcdefghijklmnopqrstuvwxyz0123456789'[b % 36]).join('');
}
