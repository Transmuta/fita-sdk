/**
 * `@fita-sh/node/winston`: winston logs in Fita, without winston becoming a dependency of the SDK.
 *
 *   import winston from 'winston'
 *   import { fitaWinston } from '@fita-sh/node/winston'
 *
 *   const log = winston.createLogger({
 *     transports: [new winston.transports.Console(), fitaWinston()]
 *   })
 *
 * It is a transport like winston's own (an object stream, with `log`), and the log keeps going to the other
 * transports. Fita gets the message and the fields, with the request's user, flags and trace, and the same
 * redaction as the other logs. `level` limits what goes, as in the other transports.
 */

import { Writable } from 'node:stream';

import { attempt, isError, messageOf, UNREADABLE } from '../../shared/src/safe.ts';
import { fita } from './index.ts';
import { internalOf } from './internal.ts';
import { fieldsWithout, levelOf } from './records.ts';
import type { Fita } from './types.ts';

const LEVEL = Symbol.for('level');
const OWN = new Set(['level', 'message']);

// npm's levels, winston's default: the lower, the more severe
const NPM: Record<string, number> = {
	error: 0,
	warn: 1,
	info: 2,
	http: 3,
	verbose: 4,
	debug: 5,
	silly: 6
};

export type WinstonOptions = {
	/** The minimum level of this transport, as in the others (`info`, `warn`…). Without it, the logger's. */
	level?: string | undefined;
};

type Info = Record<string | symbol, unknown>;

function send(client: Fita, info: Info, minimum: string | undefined): void {
	const internal = internalOf(client);
	if (!internal || !info || typeof info !== 'object') return;
	// the level without color (`colorize` changes `info.level`, and not the symbol)
	const raw = typeof info[LEVEL] === 'string' ? info[LEVEL] : info['level'];
	if (minimum && typeof raw === 'string' && raw in NPM && minimum in NPM)
		if (NPM[raw]! > NPM[minimum]!) return;
	const message = attempt(() => info['message'], UNREADABLE);
	internal.log(
		levelOf(raw),
		// `logger.info(object)` puts the whole object here
		isError(message) ? messageOf(message) : (message ?? ''),
		fieldsWithout(info, OWN),
		'winston'
	);
}

/** A winston transport that sends each log to Fita. Never throws, and never holds up the logger. */
export function fitaWinston(options: WinstonOptions = {}, client: Fita = fita): Writable {
	const write = (info: Info) => {
		try {
			send(client, info, options.level);
		} catch {
			// the app's log carries on, with or without Fita
		}
	};
	const stream = new Writable({
		objectMode: true,
		write(info: Info, _encoding, done) {
			write(info);
			done();
		}
	});
	// what winston looks for in a transport: `log` (with up to two arguments, otherwise it wraps it) and `level`
	Object.assign(stream, {
		level: options.level,
		log(info: Info, done?: () => void) {
			write(info);
			done?.();
		}
	});
	return stream;
}
