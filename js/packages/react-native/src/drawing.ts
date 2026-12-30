/**
 * How long a screen took to appear: from the navigation action (the tap, before React draws anything) to the first
 * drawing of the screen it brought. React Navigation says when the action is dispatched and when the new state is in
 * place, which is after React committed the screen; the drawing is over in the second frame after that.
 *
 * A screen with no known beginning is not measured: the first one, which belongs to the app's start, and the one the app
 * names by hand (`fita.screen`).
 */

/** Past this, something else was in the way (a paused app, an action that ended in nothing). */
const MAX_MS = 10_000;

type Frame = (callback: () => void) => unknown;
type Start = { at: number; from: number };
/** React Navigation's route: `key` says which copy of the screen it is. */
export type ShownRoute = { name: unknown; key?: unknown } | undefined;

export type Drawing = {
	/** An action was dispatched. `isNoop`: it changed nothing. */
	action(isNoop: boolean): void;
	/** The current route, at each change of state. */
	route(route: ShownRoute): void;
	/** The app left the screen: what was being measured has no end. */
	cancel(): void;
};

export function createDrawing(
	frame: Frame,
	clock: () => number,
	onDrawn: (screen: string, start: number, ms: number) => void
): Drawing {
	let started: Start | undefined;
	let waiting: { start: Start; name: string } | undefined;
	let current: unknown;

	return {
		action(isNoop) {
			// two actions in a row, before anything is drawn, are one wait
			if (!isNoop) started ??= { at: Date.now(), from: clock() };
		},
		route(route) {
			const id = route?.key ?? route?.name;
			const start = waiting?.start ?? started;
			started = undefined;
			// the same screen, with other parameters
			if (id === current) return;
			current = id;
			waiting = undefined;
			if (!start || typeof route?.name !== 'string') return;
			const mine = { start, name: route.name };
			waiting = mine;
			frame(() =>
				frame(() => {
					// another screen took its place before it was drawn
					if (waiting !== mine) return;
					waiting = undefined;
					const ms = clock() - start.from;
					if (ms <= MAX_MS) onDrawn(mine.name, start.at, ms);
				})
			);
		},
		cancel() {
			started = undefined;
			waiting = undefined;
		}
	};
}
