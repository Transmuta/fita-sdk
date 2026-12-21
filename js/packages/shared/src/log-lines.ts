/**
 * A log line the app wrote as JSON (contract/log-lines.json): the object with `message` or `msg` becomes a log with
 * its own message, level and fields. Structured loggers write one object per line to the console, and without this
 * the whole JSON was the message: no field could be filtered, and a `"severity":"warning"` arrived as `info`.
 */

import type { Level } from './options.ts';

/** Lines over this stay as text, unread: parsing is paid in the app's process, inside its `console`. */
export const MAX_LINE_BYTES = 65_536;

const NAMES: Record<string, Level> = {
	debug: 'debug',
	trace: 'debug',
	info: 'info',
	notice: 'info',
	http: 'info',
	log: 'info',
	warn: 'warn',
	warning: 'warn',
	error: 'error',
	err: 'error',
	fatal: 'error',
	crit: 'error',
	critical: 'error',
	alert: 'error',
	emerg: 'error',
	emergency: 'error'
};

/** The keys the log already carries by other means: they don't become fields. */
export const LINE_ENVELOPE: ReadonlySet<string> = new Set([
	'message',
	'msg',
	'level',
	'severity',
	'time',
	'timestamp'
]);

/** Fita's level for a logger's level, by name or by pino's number; `undefined` when it isn't one. */
export function levelName(raw: unknown): Level | undefined {
	if (typeof raw === 'number' && Number.isFinite(raw)) {
		if (raw >= 50) return 'error';
		if (raw >= 40) return 'warn';
		if (raw >= 30) return 'info';
		return 'debug';
	}
	return typeof raw === 'string' ? NAMES[raw.toLowerCase()] : undefined;
}

/** The message of a record: `message`, or else `msg`, when it is non-empty text. */
export function recordMessage(record: Record<string, unknown>): string | undefined {
	return [record['message'], record['msg']].find(
		(text): text is string => typeof text === 'string' && text !== ''
	);
}

export type LogLine = { message: string; level: Level; fields: Record<string, unknown> };

/**
 * The log in a JSON line, or `undefined` when the line isn't one (it stays as text). `level` is the one the line came
 * with, used when the object doesn't say its own. Never throws.
 */
export function readLogLine(line: string, level: Level): LogLine | undefined {
	if (line.length > MAX_LINE_BYTES) return undefined;
	const text = line.trim();
	if (!text.startsWith('{') || !text.endsWith('}')) return undefined;
	if (new TextEncoder().encode(text).length > MAX_LINE_BYTES) return undefined;
	let parsed: unknown;
	try {
		parsed = JSON.parse(text);
	} catch {
		return undefined;
	}
	if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return undefined;
	const record = parsed as Record<string, unknown>;
	const message = recordMessage(record);
	if (message === undefined) return undefined;
	return {
		message,
		level: levelName(record['level']) ?? levelName(record['severity']) ?? level,
		fields: Object.fromEntries(Object.entries(record).filter(([name]) => !LINE_ENVELOPE.has(name)))
	};
}
