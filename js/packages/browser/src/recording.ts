/**
 * Session replay seen from here: when it starts and stops, and what it needs to know about the page. The one recording is
 * `@fita-sh/browser-replay`, which the site passes in `init`; a defect in it becomes a warning, and never reaches the site.
 */

import type { Guard } from '../../shared/src/guard.ts';
import { messageOf } from '../../shared/src/safe.ts';
import type { Config } from './config.ts';
import type { Settings } from './settings.ts';
import type { Options, ReplayIntegration } from './types.ts';
import type { Visit } from './visit.ts';

export type Recording = {
	/** Did the site ask for session replay? */
	readonly wanted: boolean;
	/** What was chosen in Fita (`null` when the answer does not come): the recording only starts after it. */
	settle(settings: Settings | null): void;
	/** Starts, if it already can: with consent, after the settings, and once per page. */
	start(): void;
	stop(discard: boolean): void;
	/** The SDK is shutting down: stop, send what is left, and do not start again. */
	close(): void;
	identify(personId: string): void;
	navigate(): void;
	/** An error on the page. A handled one does not go through the page, and the recording only learns about it here. */
	error(message: string, handled: boolean): void;
	/** The visit is being recorded, or still may be: the error leads to its video. */
	covers(): boolean;
};

export function createRecording(
	c: Config,
	visit: Visit,
	{ replay, redact }: Pick<Options, 'replay' | 'redact'>,
	guard: Guard
): Recording {
	// in development nothing is sent, and neither is the recording
	const integration =
		!c.dryRun && replay && typeof replay.start === 'function' ? replay : undefined;
	let handle: ReturnType<ReplayIntegration['start']> | undefined;
	let settings: Settings | null | undefined;
	/** The error from before the recording started: it also gets the visit recorded. */
	let early = '';
	let closed = false;

	/**
	 * Not `guard.run`: that one ignores whoever is called from inside another SDK call (it is what keeps the console from
	 * looping back into it), and the recording is called precisely from inside init, identify and consent.
	 */
	function safely<T>(fn: () => T): T | undefined {
		try {
			return fn();
		} catch (error) {
			guard.warn(
				'replay',
				`internal error in session replay, the site carries on: ${messageOf(error)}`
			);
			return undefined;
		}
	}

	function error(message: string): void {
		if (handle) safely(() => handle?.error?.(message));
		else early = message;
	}

	function start(): void {
		if (!integration || closed || handle || !visit.consented || settings === undefined) return;
		handle = safely(() =>
			integration.start({
				key: c.key,
				host: c.host,
				env: c.env,
				visit: {
					sessionId: visit.sessionId,
					visitorId: visit.visitorId,
					startedAt: visit.startedAt,
					isNew: visit.isNew
				},
				personId: visit.person?.id ?? null,
				settings: settings?.replay,
				redact,
				warn: (message) => guard.warn('replay', message)
			})
		);
		if (early) error(early);
	}

	function stop(discard: boolean): void {
		const ending = handle;
		handle = undefined;
		if (ending) safely(() => ending.stop(discard));
	}

	return {
		wanted: integration !== undefined,
		settle(answer) {
			settings = answer;
			start();
		},
		start,
		stop,
		close() {
			closed = true;
			stop(false);
		},
		identify: (personId) => void safely(() => handle?.identify(personId)),
		navigate: () => void safely(() => handle?.navigate()),
		error(message, handled) {
			if (handled || !handle) error(message);
		},
		covers: () =>
			integration !== undefined && visit.consented && (!!handle || settings === undefined)
	};
}
