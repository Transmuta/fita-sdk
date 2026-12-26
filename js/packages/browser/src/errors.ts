/**
 * The error event: the exception with its chain of causes, who the user was, the flags and the last steps on the page.
 * Each error is sent only once, whether it comes from `captureError` or went unhandled.
 */

import { withDebugIds } from '../../shared/src/debug-ids.ts';
import { createSentErrors, envelope, eventId, exceptionValues } from '../../shared/src/errors.ts';
import { isIgnored } from '../../shared/src/ignore.ts';
import { readFields } from '../../shared/src/safe.ts';
import type { Config } from './config.ts';
import type { Trail } from './crumbs.ts';
import type { Flags } from './flags.ts';
import type { Outbox } from './outbox.ts';
import type { Recording } from './recording.ts';
import type { Fields } from './types.ts';
import { VERSION } from './version.ts';
import type { Visit } from './visit.ts';

const SDK = { name: 'fita-sh.browser', version: VERSION };

/** The framework that caught an unhandled error, and the route's template it happened in. */
export type Caught = { mechanism: string; route: string | undefined };

/**
 * Sends the error and returns the event's id; an error already sent returns its earlier id, and
 * one the site ignores (`ignoreErrors`), none. `handled`: the site handled
 * it (`captureError`). `caught`: a framework caught it (`internal.ts`); it goes with the route's template in place of
 * the page's address.
 */
export type Capture = (
	error: unknown,
	handled: boolean,
	fields?: Fields,
	caught?: Caught
) => string | undefined;

export function createCapture(
	c: Config,
	visit: Visit,
	flags: Flags,
	trail: Trail,
	recording: Recording,
	outbox: Outbox
): Capture {
	const sent = createSentErrors();
	return (error, handled, fields, caught) => {
		const before = sent.idOf(error);
		if (before) return before;
		const id = eventId();
		const values = exceptionValues(error, c.policy);
		const last = values.at(-1);
		if (isIgnored(c.ignoreErrors, last?.type ?? '', last?.value ?? '')) return undefined;
		sent.remember(error, id);
		const type = handled ? 'generic' : (caught?.mechanism ?? 'onerror');
		if (last) Object.assign(last, { mechanism: { type, handled } });
		const crumbs = trail.values();
		// a framework's error goes with the route's template, never the filled-in address; without a route, none
		const url = caught ? caught.route : location.href;
		recording.error(last?.value ?? '', handled);
		const data = {
			event_id: id,
			timestamp: Date.now() / 1000,
			platform: 'javascript',
			level: 'error',
			environment: c.env,
			exception: { values },
			tags: { service: c.service, ...flags.seen() },
			extra: fields && typeof fields === 'object' ? readFields(fields) : {},
			...(url ? { request: { url } } : {}),
			sdk: SDK,
			...(c.release ? { release: c.release } : {}),
			...(visit.person && visit.consented ? { user: { id: visit.person.id } } : {}),
			...(c.crumbs && crumbs.length ? { breadcrumbs: { values: crumbs } } : {}),
			...(recording.covers() ? { contexts: { replay: { replay_id: visit.sessionId } } } : {})
		};
		outbox.put({ type: 'error', data }, 3, (clean) =>
			envelope(withDebugIds({ ...clean, event_id: id }, c.policy), SDK)
		);
		return id;
	};
}
