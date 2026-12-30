/**
 * The app's lifecycle: the launch (cold, or back from the background), the screen that appears and going to the
 * background, when everything that is waiting is written to the device.
 */

import { cut } from '../../shared/src/text.ts';
import type { Guard } from '../../shared/src/guard.ts';
import type { DeviceInfo } from './native.ts';
import type { Outbox } from './outbox.ts';
import type { AppStateLike } from './types.ts';
import type { Visit } from './visit.ts';

/** Above this, the process was there before the screen (a notification, a service), and says nothing about startup. */
const MAX_START_MS = 60_000;
const MAX_SCREEN = 1000;
/** How long an app going to or coming back from the background waits for the request. */
const FLUSH_MS = 1000;

export type App = {
	/** The first launch, once, and before the first screen. */
	open: () => void;
	/** The screen that appeared. The same one again does not count. */
	show(name: unknown): void;
	/** Consent arrived: the current screen counts. */
	showAgain(): void;
	/** Starts listening to `AppState`. Returns how to stop. */
	watch(state: AppStateLike | undefined): () => void;
};

export function createApp(
	visit: Visit,
	info: DeviceInfo,
	outbox: Outbox,
	guard: Guard,
	sendEvent: (data: Record<string, unknown>) => void,
	/** The screen changed. */
	onScreen: () => void,
	/** The app is back: the visit goes on, or is another one. */
	onVisit: () => void
): App {
	let opened = false;
	/** The last screen counted in this visit. */
	let counted: string | undefined;

	function sendOpen(cold: boolean): void {
		const properties: Record<string, unknown> = { cold };
		if (cold && typeof info.processStart === 'number' && info.processStart > 0) {
			const ms = Date.now() - info.processStart;
			if (ms >= 0 && ms <= MAX_START_MS) properties['start_ms'] = ms;
		}
		sendEvent({ type: 'event', name: 'app.open', properties });
	}

	function open(): void {
		if (opened) return;
		opened = true;
		sendOpen(info.firstStart !== false);
	}

	function show(name: unknown): void {
		if (typeof name !== 'string' || name === '') return;
		open();
		// the path, the same in all mobile SDKs: a slash in front, as on the web, and the name as the app wrote
		// it (React Navigation's `Checkout` route is `/Checkout`)
		const text = cut(name, MAX_SCREEN);
		const screen = text.startsWith('/') ? text : `/${text}`;
		visit.screen = screen;
		if (screen === counted) return;
		counted = screen;
		onScreen();
		sendEvent({ type: 'pageview', path: screen });
	}

	function showAgain(): void {
		counted = undefined;
		show(visit.screen);
	}

	function toForeground(): void {
		const another = visit.resume();
		onVisit();
		sendOpen(false);
		if (another) showAgain();
		void outbox.flush(FLUSH_MS);
	}

	function toBackground(): void {
		visit.save();
		outbox.save();
		void outbox.flush(FLUSH_MS);
	}

	return {
		open,
		show,
		showAgain,
		watch(state) {
			if (typeof state?.addEventListener !== 'function') return () => {};
			let current = state.currentState ?? 'active';
			const subscription = state.addEventListener('change', (next) =>
				guard.run('appState', undefined, () => {
					if (next === 'background' && current !== 'background') toBackground();
					else if (next === 'active' && current === 'background') toForeground();
					current = next;
				})
			);
			return () => subscription.remove();
		}
	};
}
