/**
 * The app's start, which only the native side can measure: by the time JavaScript runs, most of it is over, and nothing
 * here says when and why the process was born. The rules (what is a cold and a warm start, and what is none) are in
 * `Starts.java` and `FitaStarts.mm`; a start that is not sure never gets here.
 */

import type { Device } from './device.ts';
import { parseObject, type NativeStart } from './native.ts';

/** The native side already holds these; a number it should not have sent doesn't go. */
const MAX_MS = { cold: 60_000, warm: 10_000 };

const isTime = (value: unknown): value is number => typeof value === 'number' && value >= 0;

/** Tells `onStart` of each start that ends from now on. Returns how to stop. */
export function watchStarts(
	device: Device,
	onStart: (kind: 'cold' | 'warm', at: number, ms: number) => void
): () => void {
	let watching = true;

	function next(): void {
		// an app built before the method existed, with a newer JavaScript: there are no starts
		const asked = device.call(undefined, (n) => n.nextStart?.());
		void Promise.resolve(asked)
			.then((text) => {
				if (!watching) return;
				const { start, at, ms } = parseObject<NativeStart>(text, {});
				// not an answer: asking again could go on forever
				if ((start !== 'cold' && start !== 'warm') || !isTime(at) || !isTime(ms)) return;
				if (ms <= MAX_MS[start]) onStart(start, at, ms);
				next();
			})
			.catch(() => undefined);
	}

	next();
	return () => {
		watching = false;
	};
}
