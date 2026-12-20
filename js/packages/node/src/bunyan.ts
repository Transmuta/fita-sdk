/**
 * `@fita-sh/node/bunyan`: bunyan logs in Fita, without bunyan becoming a dependency of the SDK.
 *
 *   import bunyan from 'bunyan'
 *   import { fitaBunyan } from '@fita-sh/node/bunyan'
 *
 *   const log = bunyan.createLogger({
 *     name: 'checkout',
 *     streams: [{ stream: process.stdout }, { type: 'raw', stream: fitaBunyan() }]
 *   })
 *
 * The log keeps going where it went, and Fita is one more destination, with the request's user, flags and
 * trace, and the same redaction as the other logs. It works as `raw` (the whole record) or as a plain stream
 * (the line in JSON).
 */

import type { Fita } from './types.ts';
import { fita } from './index.ts';
import { sendRecord } from './records.ts';

/** A bunyan stream: takes the record (or the line in JSON) and sends it as a log. Never throws. */
export function fitaBunyan(client: Fita = fita): { write(record: unknown): boolean } {
	return {
		write(record: unknown) {
			try {
				sendRecord(client, record, 'bunyan');
			} catch {
				// the app's log carries on, with or without Fita
			}
			return true;
		}
	};
}
