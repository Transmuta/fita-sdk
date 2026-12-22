// @vitest-environment happy-dom
// What the SDK picks up on its own, chosen in Fita item by item (contract/browser.json, `collect`): the console,
// the errors that escape the page, the page views and the Web Vitals. Off on either side is off, what Fita chose
// wins over the code, and what the code asks for (info, captureError, track) always goes.
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { afterEach, beforeEach, describe, expect, test, vi } from 'vitest';

import { askSettings, collectOf, readSettings } from '../src/settings.ts';
import type { Fita, Options } from '../src/types.ts';
import { FakeFita, openPage, settled } from './helpers.ts';

type Case = {
	note: string;
	answer: unknown;
	code: Pick<Options, 'console' | 'captureUncaught' | 'pageviews' | 'vitals'>;
	expected: {
		console: 'off' | 'warn' | 'all';
		errors: boolean;
		pageviews: boolean;
		vitals: boolean;
	};
};
const CONTRACT = JSON.parse(
	readFileSync(join(import.meta.dirname, '../../../../contract/browser.json'), 'utf8')
) as { collect: Case[] };

let fita: FakeFita;
let client: Fita;

const choose = (chosen: Record<string, unknown>) => {
	fita.settings = {
		replay: { enabled: true, sample_rate: null, on_error: null },
		traces: { sample_rate: 0 },
		...chosen
	};
};
const start = (o: Partial<Options> = {}) => (client = fita.start({ vitals: false, ...o }));
const crash = (message: string) =>
	window.dispatchEvent(new ErrorEvent('error', { error: new TypeError(message), message }));

beforeEach(() => {
	openPage();
	fita = new FakeFita();
	choose({});
});

afterEach(async () => {
	await client?.close(200);
});

describe('contract: collect', () => {
	test.each(CONTRACT.collect)('$note', ({ answer, code, expected }) => {
		expect(collectOf(code, answer === null ? null : readSettings(answer).collect)).toEqual(
			expected
		);
	});
});

describe('the console', () => {
	test("off in Fita: the site's console does not go, and fita.warn from the code does", async () => {
		choose({ console: { level: 'off' } });
		start();
		await settled();
		fita.console.warn('from the console');
		client.warn('from the code');
		await client.flush(500);
		expect(fita.logs().map((l) => l['message'])).toEqual(['from the code']);
	});

	test("'all' in Fita: console.log goes too, with the code's default", async () => {
		choose({ console: { level: 'all' } });
		start();
		await settled();
		fita.console.log('a log');
		await client.flush(500);
		expect(fita.logs().map((l) => l['message'])).toEqual(['a log']);
	});

	test('what the console wrote before the answer waits for it, and goes by the answer', async () => {
		let answer!: (r: Response) => void;
		fita.reply = (url) =>
			url.includes('/v1/browser')
				? new Promise((resolve) => (answer = resolve))
				: Promise.resolve(new Response('{"flags":{}}'));
		start();
		fita.console.warn('before the answer');
		await settled();
		answer(new Response(JSON.stringify({ console: { level: 'off' } })));
		await settled();
		await client.flush(500);
		expect(fita.logs()).toEqual([]);
	});

	test('without an answer from Fita, the code applies', async () => {
		fita.reply = async (url) =>
			url.includes('/v1/browser')
				? new Response('', { status: 503 })
				: new Response('{"flags":{}}');
		start();
		await settled();
		fita.console.warn('a warning');
		await client.flush(500);
		expect(fita.logs().map((l) => l['message'])).toEqual(['a warning']);
	});
});

describe('the errors that escape', () => {
	test('off in Fita: the unhandled error does not go, and captureError does', async () => {
		choose({ errors: { enabled: false } });
		start();
		await settled();
		crash('escaped');
		client.captureError(new Error('handled by the code'));
		await client.flush(500);
		expect(fita.errors().map((e) => e['exception'].values.at(-1).value)).toEqual([
			'handled by the code'
		]);
	});
});

describe('the page views', () => {
	test('off in Fita: no page view, at load or on a screen change, and track goes', async () => {
		choose({ pageviews: { enabled: false } });
		start();
		await settled();
		history.pushState({}, '', '/checkout');
		client.track('purchased', { revenue: 10 });
		await client.flush(500);
		expect(fita.events('pageview')).toEqual([]);
		expect(fita.events('event').map((e) => e['name'])).toEqual(['purchased']);
	});

	test('nothing chosen: the page view of the load goes after the answer', async () => {
		start();
		await settled();
		await client.flush(500);
		expect(fita.events('pageview')).toHaveLength(1);
	});
});

describe('asking Fita', () => {
	test('every visit asks, even without replay or traces in the code', async () => {
		start({ traces: false });
		await settled();
		expect(fita.asked.some((a) => a.url.includes('/v1/browser?key='))).toBe(true);
	});
});

describe("when what follows Fita's answer breaks", () => {
	// What the SDK does with the answer runs on the visitor's page: a throw there can't escape to the page, and the
	// next call must still go through (no answer stays half handled).
	const config = { host: 'https://in.example', key: 'k' } as Parameters<typeof askSettings>[0];

	test('the timeout path does not throw into the page', () => {
		vi.useFakeTimers();
		try {
			const never = (() => new Promise(() => {})) as unknown as typeof fetch;
			let calls = 0;
			askSettings(config, never, () => {
				calls++;
				throw new Error('boom');
			});
			expect(() => vi.advanceTimersByTime(10_000)).not.toThrow();
			expect(calls).toBe(1);
		} finally {
			vi.useRealTimers();
		}
	});

	test('the answer path does not reject unhandled', async () => {
		const answer = (async () =>
			new Response(JSON.stringify({ traces: { sample_rate: 0 } }))) as unknown as typeof fetch;
		const unhandled: unknown[] = [];
		const listen = (reason: unknown) => unhandled.push(reason);
		process.on('unhandledRejection', listen);
		try {
			let calls = 0;
			askSettings(config, answer, () => {
				calls++;
				throw new Error('boom');
			});
			await new Promise((resolve) => setTimeout(resolve, 20));
			expect(calls).toBe(1);
			expect(unhandled).toEqual([]);
		} finally {
			process.off('unhandledRejection', listen);
		}
	});
});
