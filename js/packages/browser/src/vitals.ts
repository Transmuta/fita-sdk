/**
 * The Web Vitals (LCP, INP, CLS, TTFB and FCP) measured with the browser's `PerformanceObserver`, the way
 * Google's `web-vitals` library does it, without the library:
 *
 *   - **FCP** and **LCP**: the `first-contentful-paint` and the last `largest-contentful-paint` before the
 *     first interaction (after it, the largest element no longer says how the page loaded);
 *   - **CLS**: the largest window of layout shifts (without the ones right after an interaction), with a gap
 *     of up to 1 s between them and up to 5 s in total;
 *   - **INP**: the slowest interaction (the 98th percentile when there are more than 50), grouped by
 *     `interactionId`;
 *   - **TTFB**: the navigation's `responseStart`.
 *
 * Times are in ms, from the page's activation (a prerendered page counts from when it was opened). A browser
 * without one of these entry types does not measure that one, and nothing here throws.
 */

import { listen, undoAll } from '../../shared/src/listen.ts';

export type Vitals = { lcp?: number; inp?: number; cls?: number; ttfb?: number; fcp?: number };

type Entry = PerformanceEntry & {
	hadRecentInput?: boolean;
	value?: number;
	interactionId?: number;
	renderTime?: number;
	loadTime?: number;
};

type Observer = { flush(): void; stop(): void };

/** Observes one entry type. `flush` delivers what the browser has not delivered yet. */
function observe(
	type: string,
	onEntries: (entries: Entry[]) => void,
	extra: Record<string, unknown> = {}
): Observer | null {
	try {
		if (typeof PerformanceObserver === 'undefined') return null;
		if (!PerformanceObserver.supportedEntryTypes?.includes(type)) return null;
		const deliver = (entries: Entry[]) => {
			try {
				if (entries.length) onEntries(entries);
			} catch {
				// a measurement that failed is left out
			}
		};
		const observer = new PerformanceObserver((list) => deliver(list.getEntries()));
		observer.observe({ type, buffered: true, ...extra });
		return {
			flush: () => deliver(observer.takeRecords?.() ?? []),
			stop: () => observer.disconnect()
		};
	} catch {
		return null;
	}
}

function navigation(): (PerformanceNavigationTiming & { activationStart?: number }) | undefined {
	try {
		return performance.getEntriesByType('navigation')[0] as
			(PerformanceNavigationTiming & { activationStart?: number }) | undefined;
	} catch {
		return undefined;
	}
}

/** Starts measuring. `read` returns what has been measured so far; `stop` turns everything off. */
export function watchVitals(): { read(): Vitals; stop(): void } {
	const out: Vitals = {};
	const observers: (Observer | null)[] = [];
	const nav = navigation();
	const activation = nav?.activationStart ?? 0;
	const since = (t: number) => Math.max(0, Math.round(t - activation));
	if (nav && nav.responseStart > 0) out.ttfb = since(nav.responseStart);

	observers.push(
		observe('paint', (entries) => {
			for (const e of entries)
				if (e.name === 'first-contentful-paint') out.fcp = since(e.startTime);
		})
	);

	let lcpFrozen = false;
	const lcp = observe('largest-contentful-paint', (entries) => {
		if (lcpFrozen) return;
		const last = entries[entries.length - 1];
		if (last) out.lcp = since(last.renderTime || last.loadTime || last.startTime);
	});
	observers.push(lcp);
	const freeze = () => {
		lcp?.flush();
		lcpFrozen = true;
		undoAll(interaction);
	};
	const interaction = lcp
		? ['keydown', 'pointerdown'].map((type) =>
				listen(window, type, freeze, { capture: true, passive: true })
			)
		: [];

	let session = 0;
	let first = 0;
	let previous = 0;
	observers.push(
		observe('layout-shift', (entries) => {
			for (const e of entries) {
				if (e.hadRecentInput || typeof e.value !== 'number') continue;
				if (session && e.startTime - previous < 1000 && e.startTime - first < 5000) {
					session += e.value;
				} else {
					session = e.value;
					first = e.startTime;
				}
				previous = e.startTime;
				if (session > (out.cls ?? 0)) out.cls = Math.round(session * 10_000) / 10_000;
			}
			if (out.cls === undefined) out.cls = 0;
		})
	);

	// the duration of each interaction (the longest of its events), keeping only the 10 slowest
	const interactions = new Map<number, number>();
	let count = 0;
	const onEvents = (entries: Entry[]) => {
		for (const e of entries) {
			const id = e.interactionId;
			if (!id) continue;
			const before = interactions.get(id);
			if (before === undefined) count++;
			if (before === undefined || e.duration > before) interactions.set(id, e.duration);
		}
		if (interactions.size > 10) {
			const keep = [...interactions].sort((a, b) => b[1] - a[1]).slice(0, 10);
			interactions.clear();
			for (const [id, duration] of keep) interactions.set(id, duration);
		}
		const slowest = [...interactions.values()].sort((a, b) => b - a);
		const index = Math.min(slowest.length - 1, Math.floor(count / 50));
		if (index >= 0) out.inp = Math.round(slowest[index]!);
	};
	observers.push(observe('event', onEvents, { durationThreshold: 40 }));
	observers.push(observe('first-input', onEvents));

	return {
		read() {
			for (const o of observers) o?.flush();
			return { ...out };
		},
		stop() {
			for (const o of observers) o?.stop();
			undoAll(interaction);
		}
	};
}
