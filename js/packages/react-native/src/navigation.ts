/** Screens through React Navigation, with only the methods of its `ref`: the package does not depend on it. */

import type { Guard } from '../../shared/src/guard.ts';
import type { NavigationRef } from './types.ts';

const POLL_MS = 100;
/** How long to wait for the `NavigationContainer` to mount: 60 s. */
const MAX_POLLS = 600;

type Container = Exclude<NavigationRef, { current: unknown }>;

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
	onRoute: (name: unknown) => void
): () => void {
	let unsubscribe: (() => void) | undefined;

	const readyContainer = () => {
		const container = resolve(ref);
		return container && (!container.isReady || container.isReady()) ? container : null;
	};
	const tellRoute = (container: Container) => {
		if (container.getCurrentRoute) onRoute(container.getCurrentRoute()?.name);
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
			unsubscribe ??= container.addListener?.('state', onState);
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
		unsubscribe?.();
	};
}
