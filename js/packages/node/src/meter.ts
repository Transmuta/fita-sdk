/**
 * A client's metrics: the aggregator (`metrics.ts`), what fills it on its own (the process, the requests) and the
 * send every minute.
 */

import { hostname } from 'node:os';

import type { Config } from './config.ts';
import { isServerless } from './discover.ts';
import type { Guard } from './guard.ts';
import { Aggregator, INTERVAL_MS, otlpMetrics } from './metrics.ts';
import type { Outbox } from './outbox.ts';
import { watchRequests } from './requests.ts';
import { watchRuntime, type Recorder } from './runtime.ts';
import { VERSION } from './version.ts';

/** How many points go in a queue item. */
const MAX_POINTS = 500;

export type Meter = {
	/** A call to `fita.metric`. */
	record: Aggregator['record'];
	/** Closes the period and queues what it has, without reading the process's numbers. */
	send(): void;
	/** The last send, with the process's numbers: only once, otherwise `beforeExit` would never end. */
	sendLast(): void;
	/** How many series are waiting to be sent. */
	pending(): number;
	stop(): void;
};

/**
 * Whose metrics these are: the service, the environment, the release and the host (in a function, without the host).
 */
function resourceOf(c: Config): Record<string, unknown>[] {
	const attributes: Record<string, string | undefined> = {
		'service.name': c.service,
		'deployment.environment.name': c.env,
		'service.version': c.release,
		// in a function, each instance has a name, and each one would be a series
		'host.name': isServerless() ? undefined : hostname()
	};
	return Object.entries(attributes).flatMap(([key, stringValue]) =>
		stringValue ? [{ key, value: { stringValue } }] : []
	);
}

/** Turns metrics on, or returns `undefined` when the mode is `off`. */
export function createMeter(
	c: Config,
	outbox: Outbox,
	guard: Guard,
	intervalMs: number = INTERVAL_MS
): Meter | undefined {
	if (c.metrics === 'off') return undefined;
	const aggregator = new Aggregator({ policy: c.policy, warn: guard.warn });
	const record: Recorder = (...call) => aggregator.record(...call);
	const requests =
		c.metrics === 'all' ? watchRequests(record, c.ignorePaths, c.ignoreStaticAssets) : undefined;
	// in a function, the process freezes between calls, and its numbers mean nothing
	const runtime = c.metrics === 'all' && !isServerless() ? watchRuntime(record) : undefined;
	let periodStart = Date.now();
	let lastSent = false;
	let stopped = false;

	function send(): void {
		if (stopped) return;
		const points = aggregator.drain();
		const start = periodStart;
		periodStart = Date.now();
		if (points.length === 0) return;
		if (c.dryRun) {
			guard.print(`(development, not sent) ${points.length} metrics`);
			return;
		}
		const resource = JSON.stringify({ attributes: resourceOf(c) });
		const scope = JSON.stringify({ name: 'fita-sh.node', version: VERSION });
		for (let i = 0; i < points.length; i += MAX_POINTS) {
			const metrics = JSON.stringify(
				otlpMetrics(points.slice(i, i + MAX_POINTS), start, periodStart)
			);
			outbox.putReady(
				'metrics',
				`{"resource":${resource},"scopeMetrics":[{"scope":${scope},"metrics":${metrics}}]}`
			);
		}
	}

	const safely = (fn: () => void) => guard.run('metrics', undefined, fn);
	const timer = setInterval(
		() =>
			safely(() => {
				runtime?.read();
				send();
			}),
		intervalMs
	);
	timer.unref();

	return {
		record: (...call) => aggregator.record(...call),
		send: () => safely(send),
		sendLast() {
			safely(() => {
				const first = !lastSent;
				lastSent = true;
				if (first && !stopped) runtime?.read();
				send();
			});
		},
		// after the last send, the aggregator doesn't count: measuring the send itself (the GC) would fill it again
		pending: () => (lastSent ? 0 : aggregator.size),
		stop() {
			stopped = true;
			requests?.stop();
			runtime?.stop();
			clearInterval(timer);
		}
	};
}
