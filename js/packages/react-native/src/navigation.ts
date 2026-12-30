/** Screens through React Navigation, with only the methods of its `ref`: the package does not depend on it. */

import type { Guard } from '../../shared/src/guard.ts';
import { undoAll } from '../../shared/src/listen.ts';
import type { Drawing, ShownRoute } from './drawing.ts';
import type { NavigationRef } from './types.ts';

const POLL_MS = 100;
/** How long to wait for the `NavigationContainer` to mount: 60 s. */
const MAX_POLLS = 600;

type Container = Exclude<NavigationRef, { current: unknown }>;
/**
 * The event of every dispatched action, before anything changes. React Navigation offers it for debugging, and says so in
 * its name: without it, the screens' times are not measured, and nothing else changes.
 */
type Actions = {
	addListener?(
		event: '__unsafe_action__',
		callback: (event?: { data?: { noop?: unknown } }) => void
	): (() => void) | undefined;
};

/** The `ref` itself, or what is in the `current` of a `useRef`. */
function resolve(ref: NavigationRef): Container | null {
	const has = (value: unknown): value is Container =>
		!!value && typeof value === 'object' && 'getCurrentRoute' in value;
	if (has(ref)) return ref;
	const { current } = ref as { current?: unknown };
	return has(current) ? current : null;
}

/** Reports the current route, once navigation is ready, and each change after that. Returns how to stop. */
export function watchNavigation(
	ref: NavigationRef,
	guard: Guard,
	onRoute: (name: unknown) => void,
	/** With device traces on: how long each screen took to appear. */
	drawing?: Drawing
): () => void {
	let attached = false;
	const cleanups: (() => void)[] = [];

	const readyContainer = () => {
		const container = resolve(ref);
		return container && (!container.isReady || container.isReady()) ? container : null;
	};
	const tellRoute = (container: Container) => {
		if (!container.getCurrentRoute) return;
		const route = container.getCurrentRoute() as ShownRoute;
		onRoute(route?.name);
		drawing?.route(route);
	};
	const watchActions = (container: Container) => {
		const undo =
			drawing &&
			(container as unknown as Actions).addListener?.('__unsafe_action__', (event) =>
				guard.run('navigation', undefined, () => drawing.action(event?.data?.noop === true))
			);
		if (undo) cleanups.push(undo);
	};
	const onState = () =>
		guard.run('navigation', undefined, () => {
			const container = readyContainer();
			if (container) tellRoute(container);
		});
	const attach = () =>
		guard.run('navigation', false, () => {
			const container = readyContainer();
			if (!container) return false;
			if (!attached) {
				attached = true;
				const undo = container.addListener?.('state', onState);
				if (undo) cleanups.push(undo);
				watchActions(container);
			}
			tellRoute(container);
			return true;
		});

	// the `NavigationContainer` mounts after init
	let polls = 0;
	const timer = setInterval(() => {
		polls++;
		if (attach() || polls >= MAX_POLLS) clearInterval(timer);
	}, POLL_MS);
	return () => {
		clearInterval(timer);
		undoAll(cleanups);
	};
}
