/**
 * What an error says besides its type, message and stack: the code and the names that the system and the database
 * drivers put on it (`ECONNREFUSED`; `23505` and the constraint that was broken).
 *
 * A closed list, and never everything on the error: a driver also puts the row's values there (pg's `detail`, mongo's
 * `keyValue`, mysql2's `sql`), and an HTTP client, the whole request with its headers.
 */

import { attempt, isError, UNREADABLE } from './safe.ts';
import { cut } from './text.ts';

const DETAILS = [
	'code',
	'errno',
	'syscall',
	'hostname',
	'address',
	'port',
	'status',
	'statusCode',
	'severity',
	'sqlState',
	'schema',
	'table',
	'column',
	'constraint'
] as const;
const MAX_TEXT = 200;
const MAX_ERRORS = 10;

export type ErrorDetails = Record<string, string | number>;

/** The details on this error alone. */
function ownDetails(error: Error): ErrorDetails {
	const out: ErrorDetails = {};
	for (const name of DETAILS) {
		const value = attempt(() => (error as unknown as Record<string, unknown>)[name], undefined);
		if (typeof value === 'string' && value) out[name] = cut(value, MAX_TEXT);
		else if (typeof value === 'number' && Number.isFinite(value)) out[name] = value;
	}
	return out;
}

/** The errors inside one that gathers several (`AggregateError`: `Promise.any`, a connection to several addresses). */
export function innerErrors(error: Error): unknown[] {
	return attempt(() => {
		const list = (error as { errors?: unknown }).errors;
		if (!Array.isArray(list)) return [];
		// another library's `errors` can be a list of anything (a validation's issues): only real errors count
		const all = list.slice(0, MAX_ERRORS) as unknown[];
		return error.name === 'AggregateError' ? all.filter((e) => e != null) : all.filter(isError);
	}, []);
}

/** The details of the error and of what caused it, by name: the closest to the error the app saw wins. */
export function errorDetails(error: unknown): ErrorDetails {
	const out: ErrorDetails = {};
	const seen = new Set<unknown>();
	const waiting: unknown[] = [error];
	while (waiting.length > 0 && seen.size < MAX_ERRORS) {
		const current = waiting.shift();
		if (!isError(current) || seen.has(current)) continue;
		seen.add(current);
		for (const [name, value] of Object.entries(ownDetails(current))) out[name] ??= value;
		waiting.push(
			...innerErrors(current),
			attempt(() => current.cause, undefined)
		);
	}
	return out;
}

/** An error as a log's field: what it is, its details, what caused it and the errors inside. */
export function plainError(error: Error): Record<string, unknown> {
	const read = (name: 'name' | 'message' | 'stack') =>
		attempt<unknown>(() => error[name], UNREADABLE);
	const cause = attempt<unknown>(() => error.cause, undefined);
	const errors = innerErrors(error);
	return {
		name: read('name'),
		message: read('message'),
		stack: read('stack'),
		...ownDetails(error),
		...(cause != null ? { cause } : {}),
		...(errors.length > 0 ? { errors } : {})
	};
}
