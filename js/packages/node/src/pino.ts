/**
 * `@fita-sh/node/pino`: pino logs in Fita, without pino becoming a dependency of the SDK.
 *
 *   import pino from 'pino'
 *   import { fitaPino } from '@fita-sh/node/pino'
 *
 *   const log = pino({}, pino.multistream([{ stream: process.stdout }, { stream: fitaPino() }]))
 *
 * The log keeps going where it went (`stdout`, in the example), and Fita is one more destination, with the
 * request's user, flags and trace, and the same redaction as the other logs. The minimum level is the higher of
 * pino's and the SDK's `logLevel`. `pino.transport` runs in another thread, away from the SDK: use `multistream`.
 */

import type { Fita } from './types.ts';
import { fita } from './index.ts';
import { sendRecord } from './records.ts';

/** A pino destination: takes each line in JSON and sends it as a log. Never throws. */
export function fitaPino(client: Fita = fita): { write(line: string): void } {
	return {
		write(line: string) {
			try {
				sendRecord(client, line, 'pino');
			} catch {
				// the app's log carries on, with or without Fita
			}
		}
	};
}
