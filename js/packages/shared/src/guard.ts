/**
 * What keeps a defect in the SDK away from the app using it: every public call runs inside `run`, which swallows
 * the error, and whatever went wrong becomes a console warning, at most once a minute for each topic.
 */

import { oncePerMinute } from './once.ts';
import { messageOf } from './safe.ts';

const PREFIX = '[fita]';

export type Guard = {
	/** Console warning, at most one per minute for each topic. Never goes through the console capture. */
	warn: (topic: string, message: string) => void;
	/** What whoever writes the app needs to see (a secret key in a page), as a console error. */
	alarm: (message: string) => void;
	/** Writes to the console what isn't sent, in `development`. */
	print: (...parts: unknown[]) => void;
	/**
	 * Runs `fn`; an error becomes a warning and `fallback`. From inside another SDK call, it doesn't even run:
	 * whatever the console writes, or the app's `beforeSend` calls, would become a loop.
	 */
	run: <T>(name: string, fallback: T, fn: () => T) => T;
};

/** `app` is what the warning calls the thing that carries on: "the app", or "the site" in the browser. */
export function createGuard(out: Console, app = 'the app'): Guard {
	// the ones from before the console capture: the SDK's warning must not come back to Fita as an app log
	const original = { debug: out.debug, warn: out.warn, error: out.error };
	const mayWarn = oncePerMinute();
	let inside = false;

	function warn(topic: string, message: string): void {
		if (!mayWarn(topic)) return;
		try {
			original.warn.call(out, PREFIX, message);
		} catch {
			// not even the console works: nothing to be done
		}
	}

	return {
		warn,
		alarm: (message) => original.error.call(out, PREFIX, message),
		print: (...parts) => original.debug.call(out, PREFIX, ...parts),
		run(name, fallback, fn) {
			if (inside) return fallback;
			inside = true;
			try {
				return fn();
			} catch (error) {
				warn(
					`internal:${name}`,
					`internal error in ${name}, ${app} carries on: ${messageOf(error)}`
				);
				return fallback;
			} finally {
				inside = false;
			}
		}
	};
}
