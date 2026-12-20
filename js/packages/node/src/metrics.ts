/**
 * The SDK's metrics (`contract/metrics.json`): `fita.metric` and the automatic ones add up here, in the process, and
 * every minute one point per series goes out, not one per call.
 *
 * **The sum goes as a delta** (what happened in the period), and not as the total since the process started: with
 * several processes of the same service on the same machine, their totals would fight over the same series, and a
 * short-lived process would die before the second point, which is the one that would give the difference.
 *
 * **The cap on series is per process.** A label that changes on every request (the order id) would make one series
 * per call, which weighs on Fita and on the bill: above the cap, the count adds up in a single series, with
 * `otel.metric.overflow`, and the SDK warns which metric it is.
 */

import { redact, redactText, type Policy } from '../../shared/src/redact.ts';
import { messageOf, readFields } from '../../shared/src/safe.ts';
import { cut } from '../../shared/src/text.ts';

export type MetricType = 'gauge' | 'counter' | 'histogram';
export type Labels = Record<string, unknown>;
export type MetricOptions = {
	/**
	 * `gauge` (the default): the last value of the minute, like the size of a queue. `counter`: the sum of the calls,
	 * like orders placed. `histogram`: how the values spread, for the p95 of a duration.
	 */
	type?: MetricType | undefined;
	/** The unit, as in OpenTelemetry: `s`, `ms`, `By` (bytes), `1` (from 0 to 1). */
	unit?: string | undefined;
};
export type MetricsMode = 'all' | 'app' | 'off';

export type Limits = {
	names: number;
	seriesPerMetric: number;
	series: number;
	forgetMs: number;
	labels: number;
	nameLength: number;
	labelNameLength: number;
	labelValueLength: number;
};

type Base = { name: string; unit: string; labels: Record<string, string>; value: number };
export type Point =
	| (Base & { type: 'gauge' | 'counter' })
	// in the distribution, `value` is the sum
	| (Base & { type: 'histogram'; count: number; counts: number[]; bounds: readonly number[] });

export const INTERVAL_MS = 60_000;
export const LIMITS: Limits = {
	names: 1000,
	seriesPerMetric: 500,
	series: 2000,
	forgetMs: 24 * 3_600_000,
	labels: 20,
	nameLength: 200,
	labelNameLength: 100,
	labelValueLength: 200
};

/** The buckets, by unit: the same in every language, because Fita adds the series up bucket by bucket. */
export const BOUNDS: Record<string, readonly number[]> = {
	s: [0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1, 2.5, 5, 7.5, 10],
	By: [
		1024, 4096, 16384, 65536, 262144, 1048576, 4194304, 16777216, 67108864, 268435456, 1073741824
	],
	default: [0, 5, 10, 25, 50, 75, 100, 250, 500, 750, 1000, 2500, 5000, 7500, 10000]
};

const TYPES: readonly string[] = ['gauge', 'counter', 'histogram'];
const OVERFLOW = { 'otel.metric.overflow': 'true' };
const METHODS = new Set([
	'GET',
	'HEAD',
	'POST',
	'PUT',
	'DELETE',
	'CONNECT',
	'OPTIONS',
	'TRACE',
	'PATCH'
]);
// how many different calls the redaction shortcut remembers within a period
const MAX_SEEN = 5000;

function modeOf(value: unknown): MetricsMode | undefined {
	if (typeof value === 'boolean') return value ? 'all' : 'off';
	if (typeof value !== 'string') return undefined;
	const text = value.trim().toLowerCase();
	if (text === 'all' || text === 'true') return 'all';
	if (text === 'off' || text === 'false') return 'off';
	return text === 'app' ? 'app' : undefined;
}

/** What is on: `FITA_METRICS` wins over the option, and a public key doesn't send metrics. */
export function metricsMode(
	option: unknown,
	fromEnv: string | undefined,
	publicKey: boolean,
	warn: (message: string) => void
): MetricsMode {
	if (publicKey) return 'off';
	for (const value of [fromEnv, option]) {
		if (value === undefined || value === null || value === '') continue;
		const mode = modeOf(value);
		if (mode) return mode;
		warn(
			`metrics "${messageOf(value)}" does not exist: use all, app (only the ones from fita.metric) or off.`
		);
	}
	return 'all';
}

/** The labels of `http.server.request.duration`: the route is the template; without it, no address goes. */
export function requestLabels(
	method: unknown,
	route: unknown,
	status: unknown
): Record<string, string> {
	const verb = typeof method === 'string' ? method.toUpperCase() : '';
	return {
		'http.request.method': METHODS.has(verb) ? verb : '_OTHER',
		...(typeof route === 'string' && route ? { 'http.route': route } : {}),
		...(typeof status === 'number' ? { 'http.response.status_code': String(status) } : {})
	};
}

type Metric = { type: MetricType; unit: string; series: Set<string> };
type Series = { metric: Metric; point: Point };

export class Aggregator {
	private readonly metrics = new Map<string, Metric>();
	private readonly limits: Limits;
	private readonly policy: Policy;
	private readonly warn: (topic: string, message: string) => void;
	private readonly now: () => number;
	private known = 0;
	private knownSince: number;
	// the current period: the series that had a call, and the shortcut for calls already redacted
	private current = new Map<string, Series>();
	private seen = new Map<string, Series | null>();

	constructor(o: {
		policy: Policy;
		warn: (topic: string, message: string) => void;
		limits?: Partial<Limits> | undefined;
		now?: (() => number) | undefined;
	}) {
		this.policy = o.policy;
		this.warn = o.warn;
		this.limits = { ...LIMITS, ...o.limits };
		this.now = o.now ?? Date.now;
		this.knownSince = this.now();
	}

	/** How many series are waiting to be sent. */
	get size(): number {
		return this.current.size;
	}

	record(rawName: unknown, value: unknown, labels?: unknown, options?: unknown): void {
		const o = (options && typeof options === 'object' ? options : {}) as Record<string, unknown>;
		if (typeof rawName !== 'string' || !rawName.trim()) return;
		if (typeof value !== 'number' || !Number.isFinite(value)) {
			this.warn(
				'metric:value',
				`metric "${rawName.slice(0, 60)}" came without a number, and was not sent.`
			);
			return;
		}
		const raw: Labels = labels && typeof labels === 'object' ? readFields(labels) : {};
		const shortcut = shortcutOf(rawName, raw);
		let series = shortcut === undefined ? undefined : this.seen.get(shortcut);
		if (series === undefined) {
			series = this.find(rawName, raw, o);
			if (shortcut !== undefined && this.seen.size < MAX_SEEN) this.seen.set(shortcut, series);
		}
		if (!series) return;
		const { metric, point } = series;
		if (typeof o['type'] === 'string' && TYPES.includes(o['type']) && o['type'] !== metric.type)
			this.warn(
				`metric:type:${point.name}`,
				`metric "${point.name}" is a ${metric.type}, and a call asked for ${o['type']}: using ${metric.type}.`
			);
		if (!metric.unit && typeof o['unit'] === 'string') metric.unit = cut(o['unit'], 63);
		if (metric.type !== 'gauge' && value < 0) {
			this.warn(
				`metric:negative:${point.name}`,
				`metric "${point.name}" (${metric.type}) does not accept negative values: the call was not sent.`
			);
			return;
		}
		if (point.type === 'histogram') {
			if (point.count === 0) {
				point.bounds = BOUNDS[metric.unit] ?? BOUNDS['default']!;
				point.counts = new Array<number>(point.bounds.length + 1).fill(0);
			}
			const i = point.bounds.findIndex((bound) => value <= bound);
			point.counts[i < 0 ? point.bounds.length : i]! += 1;
			point.count += 1;
			point.value += value;
		} else if (point.type === 'counter') point.value += value;
		else point.value = value;
		this.current.set(keyOf(point.name, point.labels), series);
	}

	/** The period's points, one per series, and the period starts over. */
	drain(): Point[] {
		const points = [...this.current.values()].map(({ metric, point }) => ({
			...point,
			unit: metric.unit
		}));
		this.current = new Map();
		this.seen = new Map();
		if (this.now() - this.knownSince >= this.limits.forgetMs) {
			this.knownSince = this.now();
			this.known = 0;
			for (const metric of this.metrics.values()) metric.series.clear();
		}
		return points;
	}

	// the series of a call, already redacted and within the caps, or nothing
	private find(rawName: string, raw: Labels, o: Record<string, unknown>): Series | null {
		const name = cut(redactText(rawName.trim(), this.policy), this.limits.nameLength);
		let metric = this.metrics.get(name);
		if (!metric) {
			if (this.metrics.size >= this.limits.names) {
				this.warn(
					'metric:names',
					`more than ${this.limits.names} metric names in this process: "${name.slice(0, 60)}" was not sent. What changes on every call cannot go in the name.`
				);
				return null;
			}
			const type = TYPES.includes(o['type'] as string) ? (o['type'] as MetricType) : 'gauge';
			metric = { type, unit: '', series: new Set() };
			this.metrics.set(name, metric);
		}
		let labels = this.labels(raw);
		let key = keyOf(name, labels);
		if (Object.keys(labels).length > 0 && !metric.series.has(key)) {
			const full =
				metric.series.size >= this.limits.seriesPerMetric || this.known >= this.limits.series;
			if (full) {
				this.warn(
					`metric:series:${name}`,
					`metric "${name}" went over the limit of label combinations in this process: ${metric.type === 'gauge' ? 'new ones are not sent' : 'new ones add up in a single series'}. Remove the label that changes on every request.`
				);
				if (metric.type === 'gauge') return null;
				labels = { ...OVERFLOW };
				key = keyOf(name, labels);
			} else {
				metric.series.add(key);
				this.known += 1;
			}
		}
		const before = this.current.get(key);
		if (before) return before;
		const base = { name, unit: '', labels, value: 0 };
		return {
			metric,
			point:
				metric.type === 'histogram'
					? { ...base, type: 'histogram', count: 0, counts: [], bounds: [] }
					: { ...base, type: metric.type }
		};
	}

	private labels(raw: Labels): Record<string, string> {
		const { labels, labelNameLength, labelValueLength } = this.limits;
		// numbers become text before redaction: a CPF given as a number is hidden like a written one. Lists and
		// objects are not labels, not even redacted
		const texts = Object.fromEntries(
			Object.entries(raw)
				.filter(([name, v]) => name !== '' && ['string', 'number', 'boolean'].includes(typeof v))
				.map(([name, v]) => [name, String(v)])
		);
		return Object.fromEntries(
			Object.entries(redact(texts, this.policy) as Record<string, string>)
				.map(([name, v]): [string, string] => [
					cut(name, labelNameLength),
					cut(v, labelValueLength)
				])
				.sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0))
				.slice(0, labels)
		);
	}
}

const keyOf = (name: string, labels: Record<string, string>): string =>
	JSON.stringify([name, labels]);

/** The call as it came, so one that repeats isn't redacted again; one that can't be read gets no shortcut. */
function shortcutOf(name: string, labels: Labels): string | undefined {
	let key = name;
	for (const label in labels) {
		const value = labels[label];
		if (typeof value === 'object' && value !== null) return undefined;
		key += `\u0000${label}\u0000${typeof value}\u0000${String(value)}`;
	}
	return key;
}

const nanos = (ms: number): string => `${ms}000000`;

/** The points in OTLP JSON (the `metrics` of a `scopeMetrics`), grouped by name, with the sum as a delta. */
export function otlpMetrics(
	points: Point[],
	startMs: number,
	endMs: number
): Record<string, unknown>[] {
	const byName = new Map<string, Point[]>();
	for (const point of points) {
		const list = byName.get(point.name);
		if (list) list.push(point);
		else byName.set(point.name, [point]);
	}
	const period = { startTimeUnixNano: nanos(startMs), timeUnixNano: nanos(endMs) };
	return [...byName].map(([name, list]) => {
		const first = list[0]!;
		const head = { name, ...(first.unit ? { unit: first.unit } : {}) };
		const attributes = (point: Point) =>
			Object.entries(point.labels).map(([key, stringValue]) => ({ key, value: { stringValue } }));
		if (first.type === 'histogram')
			return {
				...head,
				histogram: {
					aggregationTemporality: 1,
					dataPoints: list.map((p) => ({
						attributes: attributes(p),
						...period,
						count: (p as { count: number }).count,
						sum: p.value,
						bucketCounts: (p as { counts: number[] }).counts,
						explicitBounds: (p as { bounds: readonly number[] }).bounds
					}))
				}
			};
		if (first.type === 'counter')
			return {
				...head,
				sum: {
					aggregationTemporality: 1,
					isMonotonic: true,
					dataPoints: list.map((p) => ({
						attributes: attributes(p),
						...period,
						asDouble: p.value
					}))
				}
			};
		return {
			...head,
			gauge: {
				dataPoints: list.map((p) => ({
					attributes: attributes(p),
					timeUnixNano: period.timeUnixNano,
					asDouble: p.value
				}))
			}
		};
	});
}
