/**
 * This package's side of the link with `@fita-sh/node-tracing`, which registers itself under a global symbol when it
 * is installed and turned on. This package imports nothing from it: without it, every call here does nothing, and a
 * defect in it never reaches the app.
 */

import { registry, TRACING, type TracingBridge } from '../../shared/src/tracing-link.ts';

/** Calls the tracing package, if it is on; an error in it becomes `undefined`. */
export function traced<T>(fn: (bridge: TracingBridge) => T): T | undefined {
	const bridge = registry[TRACING];
	if (!bridge) return undefined;
	try {
		return fn(bridge);
	} catch {
		return undefined;
	}
}

/**
 * Runs one of the SDK's own requests outside tracing: without this, every request would become a span, which would
 * become another request. If the tracing package breaks before calling `send`, the request goes out anyway.
 */
export function untraced<T>(send: () => T): T {
	const bridge = registry[TRACING];
	if (!bridge) return send();
	let started = false;
	try {
		return bridge.suppress(() => {
			started = true;
			return send();
		});
	} catch (error) {
		if (started) throw error;
		return send();
	}
}
