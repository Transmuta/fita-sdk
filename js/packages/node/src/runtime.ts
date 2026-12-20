/**
 * The process's metrics, with OpenTelemetry's names: memory, CPU, event loop and GC pauses. Only what Node already
 * measures, with no dependency, read once per send.
 *
 * The machine's (`system.*`) are left out: inside a container, the process sees the host's CPU and memory, and each
 * app would send the whole machine's numbers as if they were its own. The collector, which runs on the machine, is
 * what sends them.
 */

import { availableParallelism } from 'node:os';
import {
	constants,
	monitorEventLoopDelay,
	performance,
	PerformanceObserver,
	type PerformanceEntry
} from 'node:perf_hooks';

export type Recorder = (
	name: string,
	value: number,
	labels: Record<string, string> | undefined,
	options: { type?: 'gauge' | 'histogram'; unit: string }
) => void;

const GC: Record<number, string> = {
	[constants.NODE_PERFORMANCE_GC_MAJOR]: 'major',
	[constants.NODE_PERFORMANCE_GC_MINOR]: 'minor',
	[constants.NODE_PERFORMANCE_GC_INCREMENTAL]: 'incremental',
	[constants.NODE_PERFORMANCE_GC_WEAKCB]: 'weakcb'
};
// how often the event loop delay is measured; it is included in the measurement, and taken out here
const RESOLUTION_MS = 20;

/** Starts measuring. `read` records the current numbers; `stop` stops. */
export function watchRuntime(record: Recorder): { read(): void; stop(): void } {
	let cpu = process.cpuUsage();
	let at = performance.now();
	let loop = performance.eventLoopUtilization();
	const delay = monitorEventLoopDelay({ resolution: RESOLUTION_MS });
	delay.enable();
	// The GC waits here for the next read. Straight into the aggregator, one from any startup (Node 22 does one) was
	// a metric yet to be sent, and a script that only turns the SDK on waited for it on exit.
	let collected: { type: string; seconds: number }[] = [];
	const gc = new PerformanceObserver((list) => {
		for (const entry of list.getEntries()) {
			const kind = (entry as PerformanceEntry & { detail?: { kind?: number } }).detail?.kind;
			const type = kind === undefined ? undefined : GC[kind];
			if (type) collected.push({ type, seconds: entry.duration / 1000 });
		}
	});
	gc.observe({ entryTypes: ['gc'] });

	return {
		read() {
			const now = performance.now();
			const used = process.cpuUsage(cpu);
			const elapsedUs = (now - at) * 1000;
			if (elapsedUs > 0) {
				const share = (used.user + used.system) / elapsedUs / availableParallelism();
				record('process.cpu.utilization', Math.min(1, share), undefined, { unit: '1' });
			}
			cpu = process.cpuUsage();
			at = now;

			const memory = process.memoryUsage();
			record('process.memory.usage', memory.rss, undefined, { unit: 'By' });
			record('v8js.memory.heap.used', memory.heapUsed, undefined, { unit: 'By' });

			const before = loop;
			loop = performance.eventLoopUtilization();
			const busy = performance.eventLoopUtilization(loop, before).utilization;
			record('nodejs.eventloop.utilization', busy, undefined, { unit: '1' });
			if (delay.count > 0) {
				const p99 = delay.percentile(99) / 1e9 - RESOLUTION_MS / 1000;
				record('nodejs.eventloop.delay.p99', Math.max(0, p99), undefined, { unit: 's' });
				delay.reset();
			}

			const last = collected;
			collected = [];
			for (const { type, seconds } of last)
				record(
					'v8js.gc.duration',
					seconds,
					{ 'v8js.gc.type': type },
					{ type: 'histogram', unit: 's' }
				);
		},
		stop() {
			delay.disable();
			gc.disconnect();
		}
	};
}
