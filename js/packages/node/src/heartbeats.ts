/**
 * Heartbeats from the SDK: "the job ran" (or failed) for the heartbeat with this slug in Monitors. It goes as the
 * Sentry check-in (Sentry Crons), which Fita already reads with the project's secret key, in the errors' queue. Fita
 * only marks a heartbeat that accepts the Sentry check-in (an option in it, off by default): a leaked key alone can't
 * silence the alert of a backup.
 */

import { eventId } from '../../shared/src/errors.ts';
import type { Config } from './config.ts';
import type { Guard } from './guard.ts';
import type { Outbox } from './outbox.ts';
import { VERSION } from './version.ts';

const SDK = { name: 'fita-sh.node', version: VERSION };
const MAX_SLUG = 128;

export type Heartbeats = {
	/** Says how the job went. A slug that won't do sends nothing, with a warning. */
	send(slug: unknown, status: 'ok' | 'error', durationMs?: number): void;
};

export function createHeartbeats(c: Config, outbox: Outbox, guard: Guard): Heartbeats {
	return {
		send(slug, status, durationMs) {
			const name = typeof slug === 'string' ? slug.trim() : '';
			if (!name || name.length > MAX_SLUG) {
				guard.warn(
					'heartbeat',
					`heartbeat needs the heartbeat's slug, as text of up to ${MAX_SLUG} characters: nothing was sent.`
				);
				return;
			}
			const body = {
				check_in_id: eventId(),
				monitor_slug: name,
				status,
				environment: c.env,
				...(c.release ? { release: c.release } : {}),
				...(typeof durationMs === 'number' && Number.isFinite(durationMs) && durationMs >= 0
					? { duration: Math.round(durationMs) / 1000 }
					: {})
			};
			const header = { sent_at: new Date().toISOString(), sdk: SDK };
			outbox.putEnvelope(
				`${JSON.stringify(header)}\n${JSON.stringify({ type: 'check_in' })}\n${JSON.stringify(body)}\n`,
				`check-in ${name} ${status}`
			);
		}
	};
}
