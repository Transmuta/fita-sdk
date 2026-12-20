/** The last door for everything that goes to Fita: the app's `beforeSend` and, after it, redaction. */

import type { Guard } from './guard.ts';
import { redactItem, type Policy } from './redact.ts';
import { attempt, UNREADABLE } from './safe.ts';

type Data = Record<string, unknown>;
type Item = { type: string; data: Data };

/**
 * What is left of the item, or `null` if the app doesn't want to send it. Redaction comes last: not even the app's
 * own code can send a password by accident.
 */
export function prepare<T extends Item>(
	item: T,
	c: { beforeSend: ((item: T) => T | null) | undefined; policy: Policy },
	guard: Pick<Guard, 'warn'>
): Data | null {
	let kept: T | null = item;
	if (c.beforeSend) {
		try {
			kept = c.beforeSend(item);
		} catch (error) {
			guard.warn(
				'beforeSend',
				`beforeSend threw an error, and the item was sent without it: ${attempt(() => String(error), UNREADABLE)}`
			);
		}
	}
	if (!kept || typeof kept !== 'object' || typeof kept.data !== 'object' || kept.data === null)
		return null;
	return redactItem(item.type, kept.data, c.policy) as Data;
}
