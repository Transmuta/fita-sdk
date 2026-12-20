/**
 * What the logger and framework integrations have in common: the JSON log record of pino and bunyan (the same format:
 * numeric `level`, `msg`, `time`…) and the status code of an error.
 *
 * Nothing here imports the app's library: pino, bunyan and the frameworks come in by the shape of what they send, and
 * the SDK stays free of dependencies.
 */

import { attempt, readFields } from '../../shared/src/safe.ts';
import { internalOf, type ErrorRequest } from './internal.ts';
import type { Fields, Fita, Level } from './types.ts';

/** Fita's level for a logger's level: the number from pino and bunyan, or the name. */
export function levelOf(raw: unknown): Level {
	if (typeof raw === 'number') {
		if (raw >= 50) return 'error';
		if (raw >= 40) return 'warn';
		if (raw >= 30) return 'info';
		return 'debug';
	}
	const name = typeof raw === 'string' ? raw.toLowerCase() : '';
	if (['error', 'fatal', 'crit', 'critical', 'alert', 'emerg', 'emergency'].includes(name))
		return 'error';
	if (name === 'warn' || name === 'warning') return 'warn';
	if (['info', 'notice', 'http', 'log'].includes(name)) return 'info';
	return 'debug';
}

// what pino and bunyan put in every record, and Fita already knows by other means
const ENVELOPE = new Set(['level', 'msg', 'time', 'pid', 'hostname', 'v']);

/** The fields of a logger's record, without those in `known` (which Fita already knows by other means). */
export const fieldsWithout = (record: object, known: ReadonlySet<string>): Fields =>
	Object.fromEntries(Object.entries(readFields(record)).filter(([name]) => !known.has(name)));

/** Turns a pino or bunyan record (the object, or the line in JSON) into a Fita log. */
export function sendRecord(client: Fita, record: unknown, origin: string): void {
	const internal = internalOf(client);
	if (!internal) return;
	if (typeof record === 'string' || record instanceof Uint8Array) {
		const text = typeof record === 'string' ? record : Buffer.from(record).toString('utf8');
		for (const line of text.split('\n')) {
			if (!line.trim()) continue;
			let parsed: unknown;
			try {
				parsed = JSON.parse(line);
			} catch {
				internal.log('info', line, undefined, origin);
				continue;
			}
			sendRecord(client, parsed, origin);
		}
		return;
	}
	if (!record || typeof record !== 'object') return;
	const r = readFields(record);
	const inError = attempt(
		() => (r['err'] as { message?: unknown } | undefined)?.message,
		undefined
	);
	const message = [r['msg'], inError].find((text) => typeof text === 'string' && text !== '');
	internal.log(levelOf(r['level']), message ?? '', fieldsWithout(r, ENVELOPE), origin);
}

const isErrorStatus = (n: unknown): n is number =>
	typeof n === 'number' && Number.isInteger(n) && n >= 400 && n <= 599;

/**
 * The status code of an error, as the frameworks read it: `status`, `statusCode`, `status_code` or Boom's
 * `output.statusCode`, between 400 and 599. With none of them, or with an error that can't be read, 500. Never
 * throws: it runs in the middle of the app's error handling, and would replace the app's error with another.
 */
export function statusOf(error: unknown): number {
	if (!error || typeof error !== 'object') return 500;
	const read = () => {
		const e = error as Record<string, unknown>;
		const output = e['output'] as Record<string, unknown> | undefined;
		return [e['status'], e['statusCode'], e['status_code'], output?.['statusCode']]
			.map((value) => (typeof value === 'string' ? Number(value) : value))
			.find(isErrorStatus);
	};
	return attempt(read, undefined) ?? 500;
}

/** The request's method and path, only if they are text. */
export const errorRequest = (request: { method?: unknown; path?: unknown }): ErrorRequest => ({
	method: typeof request.method === 'string' ? request.method : undefined,
	path: typeof request.path === 'string' ? request.path : undefined
});

/** Sends an error that became a 500 (or above), with the request's method and path. Never throws. */
export function captureServerError(
	client: Fita,
	error: unknown,
	status: number,
	mechanism: string,
	request: { method?: unknown; path?: unknown }
): void {
	try {
		if (status < 500) return;
		internalOf(client)?.capture(error, mechanism, errorRequest(request));
	} catch {
		// the integration never takes the app down
	}
}
