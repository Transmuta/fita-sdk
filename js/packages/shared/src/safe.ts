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

/** Does it have a `then`: a promise, or a query that only runs when awaited (knex, Prisma, Mongoose)? */
const isThenable = (value: unknown): value is PromiseLike<unknown> =>
	isObject(value) && attempt(() => typeof (value as { then?: unknown }).then === 'function', false);

/**
 * Calls `done` or `failed` when what the app's function returned ends, and gives back what to return to the app: the
 * value itself, or a promise with the same result. A query that only runs when awaited runs here, inside whatever is
 * around: seen as a plain value, it would end before it began. If the app never awaits it, its failure stays quiet,
 * as an un-awaited query's does; a real promise's stays unhandled.
 */
export function whenEnds<T>(result: T, done: () => void, failed: (error: unknown) => void): T {
	if (!isThenable(result)) {
		done();
		return result;
	}
	const isReal = attempt(() => result instanceof Promise, false);
	const running = isReal
		? (result as unknown as Promise<unknown>)
		: new Promise<unknown>((resolve, reject) => void result.then(resolve, reject));
	const after = running.then(
		(value) => {
			done();
			return value;
		},
		(error: unknown) => {
			failed(error);
			throw error;
		}
	);
	if (!isReal) after.catch(() => {});
	return after as T;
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
