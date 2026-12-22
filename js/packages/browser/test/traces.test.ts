// @vitest-environment happy-dom
// Browser traces and what is chosen in Fita for the site: the request linked to the server by the
// traceparent, the click and the screen change on top of it, the page load, sampling by the contract,
// consent, the redaction of the URL, and who wins between Fita and the code.
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { afterEach, beforeEach, describe, expect, test, vi } from 'vitest';

import { ratesOf } from '../../browser-replay/src/index.ts';
import { sampled } from '../../shared/src/sampling.ts';
import type { Request as Sent, SendResult } from '../../shared/src/transport.ts';
import { createClient } from '../src/client.ts';
import type { Fita, Options } from '../src/types.ts';
import { readSettings } from '../src/settings.ts';

const read = <T>(name: string): T =>
	JSON.parse(readFileSync(join(import.meta.dirname, '../../../../contract', name), 'utf8')) as T;
const DRAW = read<{
	names: { name: string; input: string; expected: string }[];
	cases: { trace_id: string; rate: number; expected: boolean; note?: string }[];
}>('traces.json');
const SITE = read<{
	span_id_prefix: string;
	settings: {
		note: string;
		answer: unknown;
		code: { replay: { sampleRate?: number; onError?: number } | null; traces?: boolean };
		expected: { replay: { sampleRate: number; onError: number } | null; traces: number };
	}[];
}>('browser.json');

const PUB = 'fita_br_pub_test1234567890';
const HOST = 'https://in-br.fita.sh';

let client: Fita;
let sent: Sent[];
let asked: string[];
let warnings: string[];
let siteCalls: { url: string; traceparent: string | null }[];
let site: () => Promise<Response>;
let settings: unknown;
let settingsStatus: number;
let answer: (req: Sent) => SendResult;

function start(o: Partial<Options> = {}): Fita {
	const keep =
		(into: string[]) =>
		(...args: unknown[]) =>
			into.push(args.map(String).join(' '));
	client = createClient({
		console: {
			debug: keep([]),
			log: keep([]),
			info: keep([]),
			warn: keep(warnings),
			error: keep([])
		} as unknown as Console,
		transport: async (req) => {
			sent.push(req);
			return answer(req);
		},
		fetch: (async (url: string) => {
			asked.push(url);
			if (!url.includes('/v1/browser')) return new Response('{"flags":{}}');
			return new Response(JSON.stringify(settings), { status: settingsStatus });
		}) as unknown as typeof fetch
	});
	client.init({ key: PUB, pageviews: false, vitals: false, ...o });
	return client;
}

type Otlp = {
	traceId: string;
	spanId: string;
	parentSpanId: string;
	name: string;
	kind: number;
	startTimeUnixNano: string;
	endTimeUnixNano: string;
	status?: { code: number };
	attributes: { key: string; value: { stringValue?: string; intValue?: number } }[];
};
const spansOf = (req: Sent) =>
	(JSON.parse(req.body) as { resourceSpans: { scopeSpans: { spans: Otlp[] }[] }[] })
		.resourceSpans[0]!.scopeSpans[0]!.spans;
const isTraces = (r: Sent) => r.url === `${HOST}/v1/traces?key=${PUB}`;
const spans = async () => {
	await client.flush(500);
	return sent.filter((r) => isTraces(r)).flatMap(spansOf);
};
const attr = (span: Otlp, key: string) => {
	const v = span.attributes.find((a) => a.key === key)?.value;
	return v?.stringValue ?? v?.intValue;
};
const settled = () => new Promise((resolve) => setTimeout(resolve, 10));
const traced = (rate: number) => ({ replay: {}, traces: { sample_rate: rate } });

beforeEach(() => {
	(window as unknown as { happyDOM: { setURL(url: string): void } }).happyDOM.setURL(
		'https://shop.example/cart'
	);
	document.body.innerHTML =
		'<button id="buy">Buy</button><p data-fita-block><button id="ana">Hi, Ana</button></p>';
	localStorage.clear();
	sent = [];
	asked = [];
	warnings = [];
	siteCalls = [];
	settings = traced(1);
	settingsStatus = 200;
	answer = () => ({ ok: true });
	site = async () => new Response('ok', { status: 201 });
	window.fetch = async (input: RequestInfo | URL, init?: RequestInit) => {
		siteCalls.push({
			url: input as string,
			traceparent: new Headers(init?.headers).get('traceparent')
		});
		return site();
	};
});

afterEach(async () => {
	vi.restoreAllMocks();
	await client?.close(200);
});

describe('contract: sampling and settings', () => {
	test.each(DRAW.cases)('$trace_id at $rate: $expected', ({ trace_id, rate, expected }) => {
		expect(sampled(trace_id, rate)).toBe(expected);
	});

	// the span's name carries the button's text (up to 100 letters) and the path of the request
	test.each(DRAW.names.filter((c) => c.input.length < 100))(
		"the span's name: $name",
		async ({ input, expected }) => {
			start();
			await settled();
			const button = document.getElementById('buy')!;
			button.textContent = input;
			button.click();
			await window.fetch('/back/529.982.247-25');
			expect((await spans()).map((s) => s.name).sort()).toEqual([
				'GET /back/[redacted]',
				`click ${expected}`
			]);
		}
	);

	test.each(SITE.settings)('settings: $note', ({ answer: body, code, expected }) => {
		const got = body === null ? null : readSettings(body);
		expect(code.replay === null ? null : ratesOf(code.replay, got?.replay)).toEqual(
			expected.replay
		);
		expect(code.traces === false ? 0 : (got?.traces ?? 0)).toBe(expected.traces);
	});
});

describe('the request and what the user did', () => {
	test('the click on top, the request below, with the same trace as the traceparent', async () => {
		start({ release: '2.14.1', service: 'shop' });
		await settled();
		document.getElementById('buy')!.click();
		await fetch('/api/checkout?token=must-not-leak#x', { method: 'post' });

		const [click, call] = (await spans()) as [Otlp, Otlp];
		expect(click.name).toBe('click Buy');
		expect(attr(click, 'fita.action')).toBe('click');
		expect(attr(click, 'fita.target')).toBe('Buy');
		expect(attr(click, 'fita.page')).toBe('/cart');
		expect(click.parentSpanId).toBe('');
		expect(call.name).toBe('POST /api/checkout');
		expect(call.kind).toBe(3);
		expect(call.parentSpanId).toBe(click.spanId);
		expect(attr(call, 'http.response.status_code')).toBe(201);
		expect(attr(call, 'url.full')).toBe('https://shop.example/api/checkout');
		expect(siteCalls[0]!.traceparent).toBe(`00-${call.traceId}-${call.spanId}-01`);
		expect(click.traceId).toBe(call.traceId);
		// the click lasts until the response: how long the user waited
		expect(BigInt(click.endTimeUnixNano)).toBe(BigInt(call.endTimeUnixNano));
		expect(BigInt(click.startTimeUnixNano)).toBeLessThanOrEqual(BigInt(call.startTimeUnixNano));
		// the visit, which links the trace to Analytics, and the site, only once per request
		expect(attr(call, 'session.id')).toBe(JSON.parse(localStorage.getItem('fita_session')!).id);
		const body = sent.find((r) => isTraces(r))!.body;
		expect(body.match(/service\.name/g)).toHaveLength(1);
		expect(body).toContain('"2.14.1"');
		expect(body).not.toContain('must-not-leak');
	});

	test("every span id has the browser's mark, also in the traceparent", async () => {
		start();
		await settled();
		document.getElementById('buy')!.click();
		await fetch('/api/a');
		for (const span of await spans())
			expect(span.spanId).toMatch(new RegExp(`^${SITE.span_id_prefix}[0-9a-f]{8}$`));
		expect(siteCalls[0]!.traceparent!.split('-')[2]).toMatch(new RegExp(`^${SITE.span_id_prefix}`));
	});

	test('two requests from the same click are two traces, each with the click', async () => {
		start();
		await settled();
		document.getElementById('buy')!.click();
		await Promise.all([fetch('/api/a'), fetch('/api/b')]);
		const all = await spans();
		expect(all.map((s) => s.name).sort()).toEqual([
			'GET /api/a',
			'GET /api/b',
			'click Buy',
			'click Buy'
		]);
		expect(new Set(all.map((s) => s.traceId)).size).toBe(2);
	});

	test('a screen change starts the trace; a loose request, after everything, starts at itself', async () => {
		start();
		await settled();
		history.pushState({}, '', '/payment');
		await Promise.resolve();
		await fetch('/api/shipping');
		const clock = performance.now();
		vi.spyOn(performance, 'now').mockImplementation(() => clock + 60_000);
		await fetch('/api/price');

		const all = await spans();
		expect(all.map((s) => s.name)).toEqual([
			'navigation /payment',
			'GET /api/shipping',
			'GET /api/price'
		]);
		expect(all[2]!.parentSpanId).toBe('');
	});

	test('text inside data-fita-block does not start a trace', async () => {
		start();
		await settled();
		const clock = performance.now();
		vi.spyOn(performance, 'now').mockImplementation(() => clock + 60_000);
		document.getElementById('ana')!.click();
		await fetch('/api/a');
		expect((await spans()).map((s) => s.name)).toEqual(['GET /api/a']);
	});

	test('a request to a third party does not become a trace', async () => {
		start();
		await settled();
		await fetch('https://payments.third.example/charge');
		expect(siteCalls[0]!.traceparent).toBeNull();
		expect(await spans()).toEqual([]);
	});

	test('XMLHttpRequest too, with the network failure as an error', async () => {
		const proto = XMLHttpRequest.prototype;
		const original = proto.send;
		proto.send = function (this: XMLHttpRequest) {
			this.dispatchEvent(new Event('error'));
			this.dispatchEvent(new Event('loadend'));
		};
		try {
			start();
			await settled();
			const xhr = new XMLHttpRequest();
			xhr.open('PUT', '/api/address');
			xhr.send();
			const call = (await spans()).find((s) => s.name === 'PUT /api/address')!;
			expect(call.status).toEqual({ code: 2 });
			expect(attr(call, 'error.type')).toBe('network');
		} finally {
			await client.close(200);
			proto.send = original;
		}
	});

	test('the page load has its own trace, with the document, from the browser itself', async () => {
		vi.spyOn(performance, 'getEntriesByType').mockReturnValue([
			{
				name: 'https://shop.example/cart?email=ana@example.com',
				requestStart: 20,
				responseEnd: 120,
				loadEventEnd: 900,
				responseStatus: 200
			}
		] as unknown as PerformanceEntryList);
		start();
		await settled();
		const [page, doc] = (await spans()) as [Otlp, Otlp];
		expect(page.name).toBe('pageload /cart');
		expect(Number(BigInt(page.endTimeUnixNano) - BigInt(page.startTimeUnixNano)) / 1e6).toBe(900);
		expect(doc.name).toBe('GET /cart');
		expect(attr(doc, 'fita.action')).toBe('document');
		expect(attr(doc, 'url.full')).toBe('https://shop.example/cart');
		expect(doc.parentSpanId).toBe(page.spanId);
	});
});

describe('when it is sent', () => {
	test('off in Fita (the default), nothing is sent, and the traceparent still goes', async () => {
		settings = traced(0);
		start();
		await settled();
		site = async () => new Response('', { status: 500 });
		await fetch('/api/a');
		expect(await spans()).toEqual([]);
		expect(siteCalls[0]!.traceparent).toMatch(/^00-[0-9a-f]{32}-[0-9a-f]{16}-01$/);
	});

	test("a trace from before Fita's answer waits for it", async () => {
		start();
		await fetch('/api/a');
		expect((await spans()).map((s) => s.name)).toContain('GET /api/a');
	});

	test('without an answer from Fita, no traces', async () => {
		settingsStatus = 503;
		start();
		await fetch('/api/a');
		await settled();
		expect(await spans()).toEqual([]);
	});

	test('not sampled, only what failed: 5xx and no response; not the 404 nor the aborted one', async () => {
		settings = traced(1e-9);
		start();
		await settled();
		await fetch('/api/ok');
		site = async () => new Response('', { status: 404 });
		await fetch('/api/not-found');
		site = async () => new Response('', { status: 503 });
		await fetch('/api/down');
		site = () => Promise.reject(new TypeError('Failed to fetch'));
		await fetch('/api/no-network').catch(() => {});
		site = () => Promise.reject(new DOMException('aborted', 'AbortError'));
		await fetch('/api/aborted').catch(() => {});
		const calls = (await spans()).filter((s) => s.kind === 3).map((s) => s.name);
		expect(calls).toEqual(['GET /api/down', 'GET /api/no-network']);
	});

	test('a fetch failure still reaches the site, unchanged', async () => {
		start({ breadcrumbs: false });
		await settled();
		const failure = new TypeError('Failed to fetch');
		site = () => Promise.reject(failure);
		await expect(fetch('/api/a')).rejects.toBe(failure);
	});

	test('with consent pending, nothing is sent, and what came before consent does not come back', async () => {
		start({ consent: 'pending' });
		await settled();
		await fetch('/api/before');
		client.consent(true);
		await fetch('/api/after');
		const names = (await spans()).map((s) => s.name);
		expect(names).toContain('GET /api/after');
		expect(names).not.toContain('GET /api/before');
	});

	test('traces: false in the code turns them off, even when on in Fita', async () => {
		start({ traces: false });
		await settled();
		await fetch('/api/a');
		expect(await spans()).toEqual([]);
		// the visit still asks: what the SDK picks up on its own is chosen there too (collect.test.ts)
		expect(asked.some((url) => url.includes('/v1/browser'))).toBe(true);
	});

	test('as the page goes away, what is queued is sent in the same instant, without a CORS preflight', async () => {
		start();
		await settled();
		await fetch('/api/a');
		client.track('purchased');
		expect(sent.filter(isTraces)).toEqual([]);
		window.dispatchEvent(new Event('pagehide'));
		// no timer in between: the page is already gone
		const out = sent.filter(isTraces);
		expect(out.flatMap(spansOf).map((s) => s.name)).toContain('GET /api/a');
		expect(out[0]!.headers).toEqual({ 'content-type': 'text/plain' });
		expect(sent.some((r) => r.url === `${HOST}/v1/events` && r.body.includes('purchased'))).toBe(
			true
		);
	});

	test('rejected by Fita, it stops sending without flooding the console', async () => {
		answer = (req) =>
			isTraces(req) ? { ok: false, retry: false, status: 403, code: 'public_key' } : { ok: true };
		start();
		await settled();
		await fetch('/api/a');
		await client.flush(500);
		await fetch('/api/b');
		await client.flush(500);
		expect(sent.filter((r) => isTraces(r))).toHaveLength(1);
		expect(warnings).toEqual([]);
	});

	test('goes through beforeSend and redaction, like the rest', async () => {
		const seen: string[] = [];
		start({
			beforeSend: (item) => {
				if (item.type === 'span') seen.push(String(item.data['name']));
				return item.type === 'span' && String(item.data['name']).includes('secret') ? null : item;
			}
		});
		await settled();
		await fetch('/api/secret');
		await fetch('/api/customer/529.982.247-25');
		const all = await spans();
		expect(seen).toContain('GET /api/secret');
		expect(JSON.stringify(all)).not.toContain('GET /api/secret');
		expect(JSON.stringify(all)).not.toContain('529.982.247-25');
		expect(JSON.stringify(all)).toContain('/api/customer/[redacted]');
	});
});

describe('session replay and Fita', () => {
	type Context = Parameters<NonNullable<Options['replay']>['start']>[0];
	const replay = (on = true) => {
		const calls: string[] = [];
		const contexts: Context[] = [];
		return {
			calls,
			contexts,
			integration: {
				name: 'replay' as const,
				start: (ctx: Context) => {
					contexts.push(ctx);
					if (!on) return null;
					return {
						identify: () => {},
						navigate: () => {},
						error: (message: string) => void calls.push(message),
						stop: () => {},
						flush: () => {}
					};
				}
			}
		};
	};
	const errors = async () => {
		await client.flush(500);
		return sent
			.filter((r) => r.url.endsWith('/envelope/'))
			.map((r) => JSON.parse(r.body.split('\n')[2]!) as Record<string, any>);
	};

	test('gets what was chosen', async () => {
		settings = {
			replay: { enabled: true, sample_rate: 0.25, on_error: 0, ignore_pages: ['/account/*'] },
			traces: {}
		};
		const { contexts, integration } = replay();
		start({ replay: integration });
		await settled();
		expect(contexts[0]!.settings).toEqual({
			enabled: true,
			sampleRate: 0.25,
			onError: 0,
			pages: [],
			ignorePages: ['/account/*']
		});
	});

	test('with Fita down, it starts with the code', async () => {
		settingsStatus = 500;
		const { contexts, integration } = replay();
		start({ replay: integration });
		await settled();
		expect(contexts).toHaveLength(1);
		expect(contexts[0]!.settings).toBeUndefined();
	});

	test('the error carries the recorded visit, and a handled one also starts recording the visit', async () => {
		const { calls, integration } = replay();
		start({ replay: integration });
		client.captureError(new Error('too early'));
		await settled();
		client.captureError(new Error('gateway down'));
		expect(calls).toEqual(['too early', 'gateway down']);
		const visit = JSON.parse(localStorage.getItem('fita_session')!).id;
		for (const event of await errors()) expect(event['contexts'].replay.replay_id).toBe(visit);
	});

	test('without a recording, or without consent, the error does not name the visit', async () => {
		const { integration } = replay(false);
		start({ replay: integration });
		await settled();
		client.captureError(new Error('a'));
		expect((await errors())[0]!['contexts']).toBeUndefined();
		await client.close(200);

		sent = [];
		start({ replay: replay().integration, consent: 'pending' });
		client.captureError(new Error('b'));
		expect((await errors())[0]!['contexts']).toBeUndefined();
	});
});
