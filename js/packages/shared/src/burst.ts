/**
 * The burst cap on logs (contract/burst.json): a loop that logs without stopping spends the plan's GB before anyone
 * sees it. Within a window of `periodMs`, at most `max` logs go out; the window starts with the first log after the
 * previous one ended. What was dropped is said once, in a log of the SDK's own, before the next window's first log or
 * at the flush. Logs at warn and above count apart, in a window of their own: a flood of info can't bury them. The
 * defaults are Logtail's: 10,000 logs per 5 s. `max` 0 turns it off.
 */

export type BurstLimits = { max: number; periodMs: number };

export const DEFAULT_BURST: BurstLimits = { max: 10_000, periodMs: 5000 };

export type Burst = {
	/**
	 * Whether the log written at `now` goes out, and how many the window before it dropped (to say first). `high` is a
	 * log at warn or above, which counts apart.
	 */
	admit(now: number, high?: boolean): { keep: boolean; summary?: number };
	/** How many were dropped and not said yet (at the flush); the window goes on, counting drops from zero. */
	drain(): number;
};

export function createBurst(limits: BurstLimits): Burst {
	const low = createWindow(limits);
	const high = createWindow(limits);
	return {
		admit: (now, urgent = false) => (urgent ? high : low).admit(now),
		drain: () => low.drain() + high.drain()
	};
}

function createWindow(limits: BurstLimits): Burst {
	let start: number | undefined;
	let count = 0;
	let dropped = 0;

	return {
		admit(now) {
			if (limits.max <= 0) return { keep: true };
			let summary: number | undefined;
			if (start === undefined || now >= start + limits.periodMs) {
				if (dropped > 0) summary = dropped;
				start = now;
				count = 0;
				dropped = 0;
			}
			const keep = count < limits.max;
			if (keep) count++;
			else dropped++;
			return summary === undefined ? { keep } : { keep, summary };
		},
		drain() {
			const n = dropped;
			dropped = 0;
			return n;
		}
	};
}

/** The burst option as the app gives it: `false` turns it off, and an unreadable value is the default. */
export function burstLimits(value: unknown, warn: (message: string) => void): BurstLimits {
	if (value === undefined) return DEFAULT_BURST;
	if (value === false) return { max: 0, periodMs: DEFAULT_BURST.periodMs };
	const whole = (n: unknown, min: number): n is number =>
		typeof n === 'number' && Number.isInteger(n) && n >= min;
	if (value && typeof value === 'object') {
		const { max = DEFAULT_BURST.max, periodMs = DEFAULT_BURST.periodMs } = value as {
			max?: unknown;
			periodMs?: unknown;
		};
		if (whole(max, 0) && whole(periodMs, 1)) return { max, periodMs };
	}
	warn(
		`burst must be false or { max, periodMs } with whole numbers: using ${DEFAULT_BURST.max} logs per ${DEFAULT_BURST.periodMs} ms.`
	);
	return DEFAULT_BURST;
}

/** The text of the SDK's own log that says what was dropped. */
export const burstMessage = (n: number): string => `fita: ${n} logs dropped by the burst cap`;
