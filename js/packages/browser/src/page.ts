/** What happens on the page: the SPA's screen change, the click, the page that loads and the one that goes away. */

import type { Guard } from '../../shared/src/guard.ts';
import { listen, undoAll } from '../../shared/src/listen.ts';
import { clicked, type Trail } from './crumbs.ts';
import type { Tracer } from './traces.ts';

/** The SPA's page change, through `history` or the back button. Returns how to undo it. */
export function watchNavigation(
	guard: Guard,
	onChange: (from: string, to: string) => void
): () => void {
	let path = location.pathname;
	const changed = () =>
		guard.run('navigation', undefined, () => {
			const from = path;
			path = location.pathname;
			if (path !== from) onChange(from, path);
		});
	const undo: (() => void)[] = (['pushState', 'replaceState'] as const).map((name) => {
		// eslint-disable-next-line @typescript-eslint/unbound-method -- called with `.apply(this)` right below
		const before = history[name];
		const patched = function (this: History, ...args: Parameters<History['pushState']>) {
			const result = before.apply(this, args);
			queueMicrotask(changed);
			return result;
		};
		history[name] = patched;
		return () => {
			if (history[name] === patched) history[name] = before;
		};
	});
	undo.push(listen(window, 'popstate', changed));
	return () => undoAll(undo);
}

/**
 * Clicks on buttons and links, in the breadcrumbs that go with the error (`trail`) and at the start of the trace of the
 * request they caused: the text and the destination, never the value of a field, and nothing from inside
 * `data-fita-block`. A click does not become an Analytics event: where people click comes from the replays, without
 * collecting anything else. Returns how to undo it.
 */
export function watchClicks(guard: Guard, tracer: Tracer, trail: Trail | undefined): () => void {
	const onClick = (event: Event) =>
		guard.run('click', undefined, () => {
			const target = clicked(event.target);
			if (!target) return;
			const { tag, text, href } = target;
			tracer.begin('click', text || tag);
			trail?.add({
				category: 'ui.click',
				message: text ? `${tag} "${text}"` : tag,
				...(href ? { data: { href } } : {})
			});
		});
	return listen(document, 'click', onClick, { capture: true, passive: true });
}

/** The browser finished loading the page. Returns how to give up. */
export function onceLoaded(then: () => void): () => void {
	// the end of `load` itself is only measured after it
	const loaded = () => void setTimeout(then, 0);
	if (document.readyState !== 'complete') return listen(window, 'load', loaded, { once: true });
	loaded();
	return () => {};
}

/**
 * The page goes away: the tab switched, closed or another page. It may come back, and go away again. Returns how to undo
 * it.
 */
export function watchLeave(onLeave: () => void): () => void {
	const undo = [
		listen(window, 'pagehide', onLeave),
		listen(document, 'visibilitychange', () => {
			if (document.visibilityState === 'hidden') onLeave();
		})
	];
	return () => undoAll(undo);
}

/** The site's unhandled errors, and promises without a `catch`. Returns how to undo it. */
export function watchUncaught(guard: Guard, capture: (error: unknown) => void): () => void {
	const undo = [
		listen(window, 'error', (e: ErrorEvent) =>
			guard.run('onerror', undefined, () => capture(e.error ?? e.message))
		),
		listen(window, 'unhandledrejection', (e: PromiseRejectionEvent) =>
			guard.run('onunhandledrejection', undefined, () => capture(e.reason))
		)
	];
	return () => undoAll(undo);
}
