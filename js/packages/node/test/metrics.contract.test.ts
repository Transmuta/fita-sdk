// The metrics contract (contract/metrics.json), case by case, in the aggregator that `fita.metric` and the automatic
// metrics use.
import { readFileSync } from 'node:fs';
import { describe, expect, test } from 'vitest';

import {
	Aggregator,
	BOUNDS,
	INTERVAL_MS,
	LIMITS,
	metricsMode,
	requestLabels,
	type Limits,
	type MetricType,
	type Point
} from '../src/metrics.ts';
import { makePolicy } from '../../shared/src/redact.ts';

type Call =
	| { send: true }
	| {
			name: string;
			value: unknown;
			labels?: Record<string, unknown>;
			type?: string;
			unit?: string;
	  };
type Expected = {
	name: string;
	type: MetricType;
	unit: string;
	labels: Record<string, string>;
	value?: number;
	count?: number;
	sum?: number;
	buckets?: Record<string, number>;
};
const contract = JSON.parse(
	readFileSync(new URL('../../../../contract/metrics.json', import.meta.url), 'utf8')
) as {
	interval_seconds: number;
	limits: Record<string, number>;
	bounds: Record<string, number[]>;
	mode: { option?: unknown; env?: string; public_key?: boolean; expected: string; note?: string }[];
	aggregate: {
		name: string;
		limits?: Record<string, number>;
		calls: Call[];
		expected: Expected[][];
	}[];
	requests: {
		name: string;
		request: { method?: string; route?: string; status?: number };
		expected: Record<string, string>;
	}[];
};

const LIMIT_NAMES: Record<string, keyof Limits> = {
	names: 'names',
	series_per_metric: 'seriesPerMetric',
	series: 'series'
};

/** The point in the contract's format, leaving out the empty buckets. */
function shape(point: Point): Expected {
	const base = { name: point.name, type: point.type, unit: point.unit, labels: point.labels };
	if (point.type !== 'histogram') return { ...base, value: point.value };
	expect(point.bounds).toEqual(contract.bounds[point.unit] ?? contract.bounds['default']);
	expect(point.counts).toHaveLength(point.bounds.length + 1);
	return {
		...base,
		count: point.count,
		sum: point.value,
		buckets: Object.fromEntries(point.counts.flatMap((n, i) => (n ? [[String(i), n]] : [])))
	};
}
const order = (points: Expected[]) =>
	[...points].sort((a, b) =>
		JSON.stringify([a.name, Object.entries(a.labels).sort()]) <
		JSON.stringify([b.name, Object.entries(b.labels).sort()])
			? -1
			: 1
	);

describe('the metrics contract', () => {
	test("the interval, the caps and the buckets are the contract's", () => {
		expect(INTERVAL_MS).toBe(contract.interval_seconds * 1000);
		expect(LIMITS).toEqual({
			names: contract.limits['names'],
			seriesPerMetric: contract.limits['series_per_metric'],
			series: contract.limits['series'],
			forgetMs: contract.limits['forget_hours']! * 3_600_000,
			labels: contract.limits['labels'],
			nameLength: contract.limits['name_length'],
			labelNameLength: contract.limits['label_name_length'],
			labelValueLength: contract.limits['label_value_length']
		});
		expect(BOUNDS).toEqual(contract.bounds);
	});

	test.each(contract.mode.map((c) => [JSON.stringify(c), c] as const))(
		'what turns on: %s',
		(_n, c) => {
			expect(metricsMode(c.option, c.env, c.public_key === true, () => {})).toBe(c.expected);
		}
	);

	test.each(contract.aggregate.map((c) => [c.name, c] as const))('%s', (_name, c) => {
		const limits = Object.fromEntries(
			Object.entries(c.limits ?? {}).map(([k, v]) => [LIMIT_NAMES[k]!, v])
		);
		const metrics = new Aggregator({ policy: makePolicy(), warn: () => {}, limits });
		const sent: Expected[][] = [];
		for (const call of c.calls) {
			if ('send' in call) sent.push(metrics.drain().map(shape));
			else metrics.record(call.name, call.value, call.labels, { type: call.type, unit: call.unit });
		}
		if (sent.length < c.expected.length) sent.push(metrics.drain().map(shape));
		expect(sent.map(order)).toEqual(c.expected.map(order));
	});

	test.each(contract.requests.map((c) => [c.name, c] as const))('the request: %s', (_n, c) => {
		expect(requestLabels(c.request.method, c.request.route, c.request.status)).toEqual(c.expected);
	});
});
