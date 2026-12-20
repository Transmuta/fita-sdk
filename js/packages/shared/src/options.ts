/**
 * The `init` options that work the same on the server, in the browser and on the phone (https://fita.sh/docs/sdk,
 * "Configuration"): the region, the log level and the batch.
 *
 * **The region** (`br`, `us`, `de`) is hardly ever needed: the key already says its own (`fita_br_…`), and data
 * doesn't move between regions. An option that says otherwise loses to the key, with a warning.
 *
 * **The batch** gathers items and sends them together, on whichever comes first: the interval, the maximum number
 * of items or the maximum number of bytes. The interval goes from 0.1 s to 60 s; the maximums can only be lowered
 * from the default (the server rejects a larger batch, and in the browser `keepalive` carries at most 64 KB). A
 * value outside the range becomes the limit, with a warning.
 */

import { messageOf } from './safe.ts';

export const REGIONS = ['br', 'us', 'de'] as const;
export type Region = (typeof REGIONS)[number];

/** The key's region wins; an option that names another one (or one that doesn't exist) becomes a warning. */
export function checkRegion(
	option: unknown,
	keyRegion: string,
	warn: (message: string) => void
): void {
	if (option === undefined || option === null || option === '') return;
	if (typeof option !== 'string' || !(REGIONS as readonly string[]).includes(option)) {
		warn(
			`the region "${messageOf(option)}" does not exist (br, us or de): using the key's, ${keyRegion}.`
		);
		return;
	}
	if (option !== keyRegion)
		warn(
			`the region option says ${option}, but the key is from ${keyRegion}: using the key's, and the data stays in ${keyRegion}.`
		);
}

export type Level = 'debug' | 'info' | 'warn' | 'error';

/** The weight of each level, which is also the log's priority in a full queue. */
export const LEVELS: Record<Level, number> = { debug: 0, info: 1, warn: 2, error: 3 };

/**
 * The minimum log level: the one asked for, or the default (`info` in production, `debug` elsewhere), with a
 * warning.
 */
export function readLevel(
	asked: unknown,
	environment: string,
	warn: (message: string) => void
): Level {
	const standard: Level = environment === 'production' ? 'info' : 'debug';
	if (asked === undefined) return standard;
	if (typeof asked === 'string' && Object.hasOwn(LEVELS, asked)) return asked as Level;
	warn(
		`the logLevel "${messageOf(asked)}" does not exist (debug, info, warn, error): using ${standard}.`
	);
	return standard;
}

export type BatchOptions = {
	/** How often to send, in ms: from 100 to 60,000. */
	intervalMs?: number | undefined;
	/** The maximum number of items in a request, up to the default. */
	maxItems?: number | undefined;
	/** The maximum number of bytes in a request, up to the default. */
	maxBytes?: number | undefined;
};

export type Batch = { intervalMs: number; maxItems: number; maxBytes: number };

const MIN_INTERVAL_MS = 100;
const MAX_INTERVAL_MS = 60_000;
const MIN_BYTES = 1024;

/** The `init` batch, within the limits. `defaults` is the default, which is also the cap of the maximums. */
export function batchOptions(
	input: unknown,
	defaults: Batch,
	warn: (message: string) => void
): Batch {
	if (input === undefined || input === null) return { ...defaults };
	if (typeof input !== 'object') {
		warn('the batch option must be { intervalMs, maxItems, maxBytes }: using the default.');
		return { ...defaults };
	}
	const o = input as Record<string, unknown>;
	const out = { ...defaults };
	const pick = (name: keyof Batch, min: number, max: number) => {
		const raw = o[name];
		if (raw === undefined) return;
		if (typeof raw !== 'number' || Number.isNaN(raw)) {
			warn(`batch.${name} must be a number: using the default, ${defaults[name]}.`);
			return;
		}
		const value = Math.min(max, Math.max(min, Math.floor(raw)));
		if (value !== raw) warn(`batch.${name} goes from ${min} to ${max}: using ${value}.`);
		out[name] = value;
	};
	pick('intervalMs', MIN_INTERVAL_MS, MAX_INTERVAL_MS);
	pick('maxItems', 1, defaults.maxItems);
	pick('maxBytes', Math.min(MIN_BYTES, defaults.maxBytes), defaults.maxBytes);
	return out;
}

/** The fraction from 0 to 1, or `undefined` when it isn't a number. */
export function fraction(value: unknown): number | undefined {
	const n = typeof value === 'string' && value.trim() !== '' ? Number(value) : value;
	if (typeof n !== 'number' || !Number.isFinite(n)) return undefined;
	return Math.min(1, Math.max(0, n));
}
