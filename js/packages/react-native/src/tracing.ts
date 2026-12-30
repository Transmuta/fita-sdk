/**
 * The device's traces, put together: what listens to the app (the start, the screens and the requests), who decides what goes
 * (`traces.ts`) and what Fita says about how much (`settings.ts`). Off in Fita, which is the default, the app's `fetch`
 * and `XMLHttpRequest` go back to being its own, unless there is a target for the `traceparent`.
 */

import type { CallGlobals } from '../../shared/src/calls.ts';
import type { Guard } from '../../shared/src/guard.ts';
import type { Config } from './config.ts';
import type { Device } from './device.ts';
import { createDrawing, type Drawing } from './drawing.ts';
import { createNetwork } from './network.ts';
import type { Outbox } from './outbox.ts';
import { createSettings, type Settings } from './settings.ts';
import { watchStarts } from './starts.ts';
import { toOtlp, Tracer } from './traces.ts';
import type { AppStateLike } from './types.ts';
import type { Visit } from './visit.ts';

export type TracingGlobals = CallGlobals & {
	performance?: { now?: () => number } | undefined;
	requestAnimationFrame?: (callback: () => void) => unknown;
};

export type Tracing = {
	/** Starts listening. Returns how to stop. */
	watch(state: AppStateLike | undefined): () => void;
	/** Measures the screens; `undefined` when they never will be. */
	drawing: Drawing | undefined;
	/** The user said yes, or no. */
	consent(granted: boolean): void;
	/** The project doesn't take the device's traces. */
	off: () => void;
};

export function createTracing(
	c: Config,
	visit: Visit,
	device: Device,
	g: TracingGlobals,
	guard: Guard,
	outbox: () => Outbox
): Tracing {
	const clock = () => g.performance?.now?.() ?? Date.now();
	// without the app's `fetch` there is no way to ask how much to send, and nothing goes
	const possible = c.traces && typeof g.fetch === 'function';
	const always = c.targets.length > 0;

	const tracer = new Tracer(visit, device, clock, (ids, span) => {
		const { name, attributes } = span;
		outbox().put({ type: 'span', data: { name, attributes } }, span.error ? 3 : 1, (clean) =>
			toOtlp(clean, ids, span)
		);
		// an answer past its 5 minutes is asked for again
		settings.refresh();
	});
	const network = createNetwork(g, c.targets, tracer, guard);
	const settings: Settings = createSettings(c, device, guard, network.ask, {
		isWanted: () => visit.consented,
		onRate(rate) {
			if (rate > 0) outbox().restoreSpans();
			else outbox().dropSpans();
			tracer.setRate(rate);
			listen();
		},
		onRefused: off
	});
	const drawing =
		possible && typeof g.requestAnimationFrame === 'function'
			? createDrawing(
					(callback) => g.requestAnimationFrame!(callback),
					clock,
					(screen, start, ms) =>
						guard.run('drawing', undefined, () => tracer.screen(screen, start, ms))
				)
			: undefined;

	function listen(): void {
		if (always || tracer.measures) network.watch();
		else network.unwatch();
	}

	function off(): void {
		tracer.stop();
		settings.stop();
		outbox().dropSpans();
		listen();
	}

	return {
		drawing,
		off,
		watch(state) {
			if (!possible) tracer.stop();
			listen();
			if (!possible) return network.unwatch;
			if (visit.consented) settings.refresh();
			const unwatchStarts = watchStarts(device, (kind, at, ms) =>
				guard.run('starts', undefined, () => tracer.start(kind, at, ms))
			);
			const subscription = state?.addEventListener?.('change', (next) =>
				guard.run('traces', undefined, () => {
					if (next === 'background') drawing?.cancel();
					else if (next === 'active' && visit.consented) settings.refresh();
				})
			);
			return () => {
				subscription?.remove();
				unwatchStarts();
				settings.stop();
				network.unwatch();
			};
		},
		consent(granted) {
			if (!possible) return;
			if (granted) settings.refresh();
			else {
				tracer.drop();
				outbox().dropSpans();
			}
			listen();
		}
	};
}
