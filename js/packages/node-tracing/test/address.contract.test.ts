// The address of an outgoing request in its span: the same path as in the breadcrumbs (contract/breadcrumbs.json).
import { readFileSync } from 'node:fs';
import { SpanKind } from '@opentelemetry/api';
import type { ReadableSpan } from '@opentelemetry/sdk-trace';
import type { Instrumentation } from '@opentelemetry/instrumentation';
import { afterEach, describe, expect, test, vi } from 'vitest';

import { registry, SINK, type SpanSink } from '../../shared/src/tracing-link.ts';
import { warnUnsupported } from '../src/instrumentations.ts';
import { resourceSpans, safeAddress } from '../src/otlp.ts';

const { urls } = JSON.parse(
	readFileSync(new URL('../../../../contract/breadcrumbs.json', import.meta.url), 'utf8')
) as { urls: { name: string; input: string; expected: string }[] };
const web = urls.filter((u) => u.expected.startsWith('http'));

test.each(web)('$name', ({ input, expected }) => {
	const query = /\?[^#]*/.exec(input)?.[0] ?? '';
	const { host, pathname } = new URL(input);
	const path = decodeURI(new URL(expected).pathname);
	expect(safeAddress({ 'url.full': input, 'url.path': pathname, 'server.address': host })).toEqual({
		'url.full': expected + query,
		'url.path': path,
		'server.address': host
	});
	// the older names, and the path without the whole address
	expect(safeAddress({ 'http.target': pathname + query, 'net.peer.name': host })).toMatchObject({
		'http.target': path + query
	});
});

describe('which spans', () => {
	const span = (kind: SpanKind) =>
		({
			spanContext: () => ({ traceId: 'a', spanId: 'b' }),
			name: 'POST',
			kind,
			startTime: [0, 0],
			endTime: [0, 0],
			attributes: { 'url.full': 'https://hooks.slack.com/services/T0/B0/secret' },
			events: [],
			status: { code: 0 },
			instrumentationScope: { name: 'http' }
		}) as unknown as ReadableSpan;
	const sent = (kind: SpanKind, full = false) =>
		JSON.stringify(resourceSpans([span(kind)], {}, (a) => a, full));

	test('the outgoing ones; the app can keep the whole path', () => {
		expect(sent(SpanKind.CLIENT)).not.toContain('secret');
		expect(sent(SpanKind.CLIENT, true)).toContain('secret');
		expect(sent(SpanKind.SERVER)).toContain('secret');
	});
});

describe('a library in a version its instrumentation does not know', () => {
	afterEach(() => void delete registry[SINK]);
	const warned = (name: string, supportedVersions: string[], others: string[] = []) => {
		const warn = vi.fn();
		registry[SINK] = { warn } as unknown as SpanSink;
		warnUnsupported({
			instrumentationName: 'one',
			getModuleDefinitions: () => [name, ...others].map((one) => ({ name: one, supportedVersions }))
		} as unknown as Instrumentation);
		return warn.mock.calls.length;
	};

	test('warns, and only then', () => {
		// pg 8 is installed
		expect(warned('pg', ['>=3 <8'])).toBe(1);
		expect(warned('pg', ['>=3 <8', '>=8 <9'])).toBe(0);
		expect(warned('pg', ['>=8.0.3 <9'])).toBe(0);
		expect(warned('pg', ['*'])).toBe(0);
		expect(warned('not-installed', ['>=3 <8'])).toBe(0);
		expect(warned('http', ['<1'])).toBe(0);
		// redis 4 and up is hooked through @redis/client
		expect(warned('pg', ['>=3 <8'], ['@pg/client'])).toBe(0);
	});
});
