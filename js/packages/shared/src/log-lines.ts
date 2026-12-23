/**
 * A log line the app wrote as JSON (contract/log-lines.json): the object becomes a log with its own level and fields.
 * Structured loggers write one object per line to the console, and without this the whole JSON was the message: no
 * field could be filtered, and a `"severity":"warning"` arrived as `info`. The message is `message` or `msg`; a logger
 * that writes only an event and its data keeps the line as the message, and still gets its level and fields.
 */

import type { Level } from './options.ts';

/** Lines over this stay as text, unread: parsing is paid in the app's process, inside its `console`. */
export const MAX_LINE_BYTES = 65_536;

/** Fita's level for each logger's level name (contract/log-lines.json, `names.levels`). */
export const LEVEL_OF_NAME: Readonly<Record<string, Level>> = {
	debug: 'debug',
	dbug: 'debug',
	trace: 'debug',
	verbose: 'debug',
	silly: 'debug',
	fine: 'debug',
	finer: 'debug',
	finest: 'debug',
	info: 'info',
	information: 'info',
	informational: 'info',
	notice: 'info',
	http: 'info',
	log: 'info',
	config: 'info',
	warn: 'warn',
	warning: 'warn',
	error: 'error',
	eror: 'error',
	err: 'error',
	severe: 'error',
	fatal: 'error',
	panic: 'error',
	dpanic: 'error',
	crit: 'error',
	critical: 'error',
	alert: 'error',
	emerg: 'error',
	emergency: 'error'
};

/**
 * The names loggers give the message and the level, in order: winston, pino, bunyan and zap (`message`, `msg`),
 * Serilog (`@m`, `@l`), GELF (`short_message`), logfmt and log15 (`lvl`), Python's logging (`levelname`) and Elastic's
 * ECS (`log.level`).
 */
export const MESSAGE_NAMES: readonly string[] = ['message', 'msg', '@m', 'short_message'];
export const LEVEL_NAMES: readonly string[] = [
	'level',
	'severity',
	'lvl',
	'levelname',
	'loglevel',
	'@l',
	'log.level'
];
/** The names of the time, which leave the fields: the log already has its own. */
export const TIME_NAMES: readonly string[] = ['timestamp', 'time', 'ts', '@t', '@timestamp'];

/** The keys the log already carries by other means: they don't become fields. */
export const LINE_ENVELOPE: ReadonlySet<string> = new Set([
	...MESSAGE_NAMES,
	...LEVEL_NAMES,
	...TIME_NAMES
]);

/** Fita's level for a logger's level, by name or by pino's number; `undefined` when it isn't one. */
export function levelName(raw: unknown): Level | undefined {
	if (typeof raw === 'number' && Number.isFinite(raw)) {
		if (raw >= 50) return 'error';
		if (raw >= 40) return 'warn';
		if (raw >= 30) return 'info';
		return 'debug';
	}
	return typeof raw === 'string' ? LEVEL_OF_NAME[raw.toLowerCase()] : undefined;
}

/** The message of a record: the first of its names that holds non-empty text. */
export function recordMessage(record: Record<string, unknown>): string | undefined {
	return MESSAGE_NAMES.map((name) => record[name]).find(
		(text): text is string => typeof text === 'string' && text !== ''
	);
}

/** The level of a record: the first of its names whose value is on the list. */
export function recordLevel(record: Record<string, unknown>): Level | undefined {
	for (const name of LEVEL_NAMES) {
		const level = levelName(record[name]);
		if (level) return level;
	}
	return undefined;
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
	return {
		message: recordMessage(record) ?? text,
		level: recordLevel(record) ?? level,
		fields: Object.fromEntries(Object.entries(record).filter(([name]) => !LINE_ENVELOPE.has(name)))
	};
}
