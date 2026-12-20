/**
 * Reading what belongs to the app without breaking on it. A getter, a `Proxy`, a `toString` or a `toJSON` of the app
 * may throw when read, and what it throws may not even be an `Error`. Reading through here loses only the value that
 * can't be read, never the whole request nor the app's call.
 */

/** What takes the place of a value that can't be read. */
export const UNREADABLE = '[unreadable]';

/** The result of `read`, or `otherwise` if it throws. */
export function attempt<T>(read: () => T, otherwise: T): T {
	try {
		return read();
	} catch {
		return otherwise;
	}
}

/** `value instanceof Error`, also for a `Proxy` that throws when asked what it is. */
export function isError(value: unknown): value is Error {
	return attempt(() => value instanceof Error, false);
}

/** Does it have an identity, so it can be a key in a `WeakMap`? */
export const isObject = (value: unknown): value is object =>
	(typeof value === 'object' && value !== null) || typeof value === 'function';

/** The text of anything the app threw or passed, for a warning: the message, if it is an error. */
export function messageOf(thrown: unknown): string {
	return attempt(() => (isError(thrown) ? thrown.message : String(thrown)), UNREADABLE);
}

/** A shallow copy of the app's fields: one that throws when read becomes `[unreadable]`, and the others stay. */
export function readFields(fields: object): Record<string, unknown> {
	try {
		return { ...fields };
	} catch {
		const names = attempt(() => Object.keys(fields), []);
		return Object.fromEntries(
			names.map((name) => [
				name,
				attempt<unknown>(() => (fields as Record<string, unknown>)[name], UNREADABLE)
			])
		);
	}
}
