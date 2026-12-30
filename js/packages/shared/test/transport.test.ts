import { afterEach, describe, expect, test, vi } from 'vitest';

import { fetchTransport, Lane, waitMs, type SendResult } from '../src/transport.ts';

afterEach(() => vi.useRealTimers());

function lane(results: SendResult[], o: Partial<ConstructorParameters<typeof Lane>[0]> = {}) {
	const sent: string[][] = [];
	const refused: [number, string][] = [];
	const dropped: number[] = [];
	const l = new Lane({
		maxItems: 3,
		maxBytes: 1000,
		maxBuffer: 10_000,
		intervalMs: 1000,
		send: async (items) => {
			sent.push(items);
			return results.shift() ?? { ok: true };
		},
		onRefused: (s, c) => refused.push([s, c]),
		onDropped: (n) => dropped.push(n),
		...o
	});
	return { l, sent, refused, dropped };
}

describe('the send queue', () => {
	test('gathers up to the item limit and sends the rest later', async () => {
		const { l, sent } = lane([]);
		for (const n of [1, 2, 3, 4]) l.push(`"${n}"`, 1);
		expect(await l.flush(1000)).toBe(true);
		expect(sent).toEqual([['"1"', '"2"', '"3"'], ['"4"']]);
	});

	test('waits for the interval before sending just a little', async () => {
		vi.useFakeTimers();
		const { l, sent } = lane([]);
		l.push('"a"', 1);
		await vi.advanceTimersByTimeAsync(500);
		expect(sent).toEqual([]);
		await vi.advanceTimersByTimeAsync(600);
		expect(sent).toEqual([['"a"']]);
	});

	test('without a connection, keeps items and tries again with growing backoff', async () => {
		vi.useFakeTimers();
		const { l, sent } = lane([
			{ ok: false, retry: true },
			{ ok: false, retry: true }
		]);
		l.push('"a"', 3);
		await vi.advanceTimersByTimeAsync(1000);
		expect(sent).toHaveLength(1);
		await vi.advanceTimersByTimeAsync(1000);
		expect(sent).toHaveLength(2);
		await vi.advanceTimersByTimeAsync(1500);
		expect(sent).toHaveLength(2);
		await vi.advanceTimersByTimeAsync(600);
		expect(sent).toHaveLength(3);
		expect(l.size).toBe(0);
	});

	test('respects Retry-After', async () => {
		vi.useFakeTimers();
		const { l, sent } = lane([{ ok: false, retry: true, retryAfterMs: 30_000 }]);
		l.push('"a"', 3);
		await vi.advanceTimersByTimeAsync(1000);
		await vi.advanceTimersByTimeAsync(20_000);
		expect(sent).toHaveLength(1);
		await vi.advanceTimersByTimeAsync(10_000);
		expect(sent).toHaveLength(2);
	});

	test('a rejection (4xx) warns and drops, with no retry', async () => {
		const { l, sent, refused } = lane([
			{ ok: false, retry: false, status: 401, code: 'invalid_key' }
		]);
		l.push('"a"', 3);
		expect(await l.flush(1000)).toBe(true);
		expect(sent).toHaveLength(1);
		expect(refused).toEqual([[401, 'invalid_key']]);
	});

	test('when full, drops the lowest priority first, and errors stay', async () => {
		const { l, sent, dropped } = lane([], { maxBuffer: 30, maxItems: 100, intervalMs: 60_000 });
		l.push('"error-1"', 3);
		l.push('"debug1"', 0);
		l.push('"info-1"', 1);
		l.push('"debug2"', 0);
		l.push('"error-2"', 3);
		await l.flush(1000);
		expect(dropped.reduce((a, b) => a + b, 0)).toBeGreaterThan(0);
		const all = sent.flat();
		expect(all).toContain('"error-1"');
		expect(all).toContain('"error-2"');
		expect(all).not.toContain('"debug1"');
	});

	test('flush gives up at the timeout, without hanging', async () => {
		const { l } = lane([], { send: () => new Promise(() => {}) });
		l.push('"a"', 1);
		expect(await l.flush(50)).toBe(false);
	});

	test('when the page leaves, sends at once, even with a request in flight, and nothing goes twice', async () => {
		const answers: ((r: SendResult) => void)[] = [];
		const sent: string[][] = [];
		const { l } = lane([], {
			send: (items) => {
				sent.push(items);
				return new Promise((resolve) => answers.push(resolve));
			}
		});
		l.push('"a"', 1);
		const done = l.flush(1000);
		await vi.waitFor(() => expect(sent).toEqual([['"a"']]));
		l.push('"b"', 1);
		l.leave();
		// at the same instant: no timer runs after the page is gone
		expect(sent).toEqual([['"a"'], ['"b"']]);
		l.leave();
		expect(sent).toHaveLength(2);
		for (const answer of answers) answer({ ok: true });
		expect(await done).toBe(true);
		expect(l.size).toBe(0);
	});

	test('a failed send on leaving is tried again, if the page is still here', async () => {
		vi.useFakeTimers();
		const { l, sent } = lane([{ ok: false, retry: true }]);
		l.push('"a"', 1);
		l.leave();
		await vi.advanceTimersByTimeAsync(1100);
		expect(sent).toEqual([['"a"'], ['"a"']]);
		expect(l.size).toBe(0);
	});

	describe('with several requests at once', () => {
		/** A send that answers when told to. */
		function held(parallel: number) {
			const answers: ((r: SendResult) => void)[] = [];
			const made = lane([], {
				maxItems: 1,
				intervalMs: 0,
				parallel,
				send: () => new Promise((resolve) => answers.push(resolve))
			});
			return { ...made, answers };
		}
		const down: SendResult = { ok: false, retry: true };

		test('up to the limit go together, and the next one goes when one is answered', async () => {
			const { l, answers } = held(3);
			for (const n of [1, 2, 3, 4, 5]) l.push(`"${n}"`, 3);
			const done = l.flush(1000);
			expect(answers).toHaveLength(3);
			answers[1]!({ ok: true });
			await vi.waitFor(() => expect(answers).toHaveLength(4));
			for (let i = 0; i < 5; i++) {
				await vi.waitFor(() => expect(answers.length).toBeGreaterThan(i));
				answers[i]!({ ok: true });
			}
			expect(await done).toBe(true);
			expect(l.size).toBe(0);
		});

		test('one pushed with a request in flight does not wait for its answer', async () => {
			vi.useFakeTimers();
			const { l, answers } = held(3);
			l.push('"a"', 3);
			await vi.advanceTimersByTimeAsync(1);
			expect(answers).toHaveLength(1);
			l.push('"b"', 3);
			await vi.advanceTimersByTimeAsync(1);
			expect(answers).toHaveLength(2);
		});

		test('failing together counts once: the wait is 1 s, then a single request finds out', async () => {
			vi.useFakeTimers();
			const { l, answers } = held(3);
			for (const n of [1, 2, 3, 4]) l.push(`"${n}"`, 3);
			await vi.advanceTimersByTimeAsync(1);
			for (const answer of answers.splice(0)) answer(down);
			await vi.advanceTimersByTimeAsync(900);
			expect(answers).toHaveLength(0);
			await vi.advanceTimersByTimeAsync(150);
			expect(answers).toHaveLength(1);
			answers.splice(0)[0]!({ ok: true });
			await vi.advanceTimersByTimeAsync(1);
			expect(answers).toHaveLength(3);
			for (const answer of answers.splice(0)) answer({ ok: true });
			await vi.advanceTimersByTimeAsync(1);
			expect(l.size).toBe(0);
		});

		test('on the way out, one failure does not give up on those still in flight', async () => {
			const { l, answers } = held(2);
			l.push('"a"', 3);
			l.push('"b"', 3);
			let result: boolean | undefined;
			const done = l.flush(1000, false, true).then((r) => (result = r));
			answers[0]!(down);
			await new Promise((r) => setTimeout(r, 20));
			expect(result).toBeUndefined();
			answers[1]!({ ok: true });
			await done;
			expect(result).toBe(false);
			expect(l.size).toBe(1);
		});

		test("one that works doesn't undo the wait another was told to make", async () => {
			vi.useFakeTimers();
			const { l, answers } = held(2);
			l.push('"a"', 3);
			l.push('"b"', 3);
			await vi.advanceTimersByTimeAsync(1);
			const [a, b] = answers.splice(0);
			a!({ ok: false, retry: true, retryAfterMs: 30_000 });
			await vi.advanceTimersByTimeAsync(1);
			b!({ ok: true });
			await vi.advanceTimersByTimeAsync(20_000);
			expect(answers).toHaveLength(0);
			await vi.advanceTimersByTimeAsync(10_100);
			expect(answers).toHaveLength(1);
		});
	});

	test('once closed, takes nothing more', async () => {
		const { l, sent } = lane([]);
		l.close();
		l.push('"a"', 1);
		expect(await l.flush(100)).toBe(true);
		expect(sent).toEqual([]);
	});
});

test('a send that throws counts as a network failure: the queue keeps the item and tries again', async () => {
	vi.useFakeTimers();
	let calls = 0;
	const { l } = lane([], {
		send: async () => {
			if (++calls === 1) throw new Error('defect');
			return { ok: true };
		}
	});
	l.push('"a"', 1);
	await vi.advanceTimersByTimeAsync(1000);
	expect([calls, l.size]).toEqual([1, 1]);
	await vi.advanceTimersByTimeAsync(1000);
	expect([calls, l.size]).toEqual([2, 0]);
});

describe('sending through fetch', () => {
	test("keepalive stops at the browser's cap for all the requests in flight, not for each one", async () => {
		const kept: (boolean | undefined)[] = [];
		const answers: ((r: Response) => void)[] = [];
		const send = fetchTransport({
			timeoutMs: 1000,
			keepalive: true,
			fetch: ((_url: string, init: RequestInit) => {
				kept.push(init.keepalive);
				return new Promise((resolve) => answers.push(resolve));
			}) as typeof fetch
		});
		const request = { url: 'https://in-br.fita.sh/x', headers: {}, body: 'x'.repeat(40_000) };
		const first = send(request);
		const second = send(request);
		for (const answer of answers) answer(new Response('{}'));
		await Promise.all([first, second]);
		void send(request);
		expect(kept).toEqual([true, undefined, true]);
	});

	test('a keepalive request without an answer says so: the browser may still deliver it', async () => {
		const send = (keepalive: boolean) =>
			fetchTransport({
				timeoutMs: 1000,
				keepalive,
				fetch: () => Promise.reject(new TypeError('Failed to fetch'))
			})({ url: 'https://in-br.fita.sh/x', headers: {}, body: 'x' });
		expect(await send(true)).toEqual({ ok: false, retry: true, keptAlive: true });
		expect(await send(false)).toEqual({ ok: false, retry: true });
	});

	const call = (status: number, init: { body?: string; headers?: Record<string, string> } = {}) => {
		const seen: { url: string; init: RequestInit }[] = [];
		const fetch = (async (url: string, req: RequestInit) => {
			seen.push({ url, init: req });
			return new Response(init.body ?? null, { status, headers: init.headers ?? {} });
		}) as unknown as typeof globalThis.fetch;
		return {
			seen,
			send: fetchTransport({
				timeoutMs: 1000,
				fetch,
				gzip: (b) => new TextEncoder().encode(`gz:${b}`)
			})
		};
	};

	test('202 is success; a large body goes in gzip; a redirect is refused', async () => {
		const { seen, send } = call(202);
		expect(await send({ url: 'https://x/v1/logs', headers: {}, body: 'a'.repeat(2000) })).toEqual({
			ok: true
		});
		expect((seen[0]!.init.headers as Record<string, string>)['content-encoding']).toBe('gzip');
		expect(seen[0]!.init.redirect).toBe('manual');
	});

	test('a redirect is a rejection, with no retry: the key does not go to another address', async () => {
		expect(
			await call(302, { headers: { location: 'https://other.example/' } }).send({
				url: 'https://x',
				headers: {},
				body: ''
			})
		).toEqual({ ok: false, retry: false, status: 302, code: 'redirect' });
	});

	test('429 and 503 are retried, with Retry-After', async () => {
		expect(
			await call(429, { headers: { 'retry-after': '7' } }).send({
				url: 'https://x',
				headers: {},
				body: ''
			})
		).toEqual({
			ok: false,
			retry: true,
			retryAfterMs: 7000
		});
		expect(await call(503).send({ url: 'https://x', headers: {}, body: '' })).toEqual({
			ok: false,
			retry: true
		});
	});

	test('a 4xx brings the rejection code', async () => {
		const out = await call(403, {
			body: '{"error":{"code":"product_not_in_plan","message":"x"}}'
		}).send({
			url: 'https://x',
			headers: {},
			body: ''
		});
		expect(out).toEqual({ ok: false, retry: false, status: 403, code: 'product_not_in_plan' });
	});

	test('a rejection without a readable code gives the status, and a failing gzip sends the body as it is', async () => {
		const sent: unknown[] = [];
		const send = fetchTransport({
			timeoutMs: 1000,
			gzip: () => {
				throw new Error('out of memory');
			},
			fetch: async (_url, init) => {
				sent.push(init?.body, new Headers(init?.headers).get('content-encoding'));
				return new Response('<html>', { status: 400 });
			}
		});
		const body = 'a'.repeat(2000);
		expect(await send({ url: 'https://x', headers: {}, body })).toEqual({
			ok: false,
			retry: false,
			status: 400,
			code: 'http_400'
		});
		expect(sent).toEqual([body, null]);
	});

	test('a Retry-After date counts until it, and the cap is 5 min', async () => {
		const wait = async (value: string) => {
			const out = await call(429, { headers: { 'retry-after': value } }).send({
				url: 'https://x',
				headers: {},
				body: ''
			});
			return (out as { retryAfterMs?: number }).retryAfterMs;
		};
		const soon = await wait(new Date(Date.now() + 60_000).toUTCString());
		expect(soon).toBeGreaterThan(55_000);
		expect(soon).toBeLessThanOrEqual(60_000);
		expect(await wait('86400')).toBe(300_000);
		expect(await wait('soon')).toBeUndefined();
	});

	test('a network failure is retried', async () => {
		const send = fetchTransport({
			timeoutMs: 1000,
			fetch: async () => {
				throw new TypeError('fetch failed');
			}
		});
		expect(await send({ url: 'https://x', headers: {}, body: '' })).toEqual({
			ok: false,
			retry: true
		});
	});
});

describe('what the browser refuses', () => {
	const sendWith = async (body: string) => {
		const inits: RequestInit[] = [];
		const send = fetchTransport({
			timeoutMs: 1000,
			keepalive: true,
			fetch: async (_url, init) => (inits.push(init!), new Response(''))
		});
		await send({ url: 'https://x', headers: {}, body });
		return inits[0]!;
	};

	test('keepalive goes up to 64 KB, counted in bytes', async () => {
		expect((await sendWith('a'.repeat(64 * 1024))).keepalive).toBe(true);
		expect((await sendWith('a'.repeat(64 * 1024 + 1))).keepalive).toBeUndefined();
		expect((await sendWith('€'.repeat(40_000))).keepalive).toBeUndefined();
	});

	test('without AbortSignal.timeout (Safari before 16), sends anyway', async () => {
		const own = Object.getOwnPropertyDescriptor(AbortSignal, 'timeout')!;
		Object.defineProperty(AbortSignal, 'timeout', { configurable: true, value: undefined });
		try {
			expect((await sendWith('a')).signal).toBeNull();
		} finally {
			Object.defineProperty(AbortSignal, 'timeout', own);
		}
	});
});

test('waitMs: the timeout setTimeout understands', () => {
	expect([5, '7', 0, -1, NaN, undefined, 'soon'].map(waitMs)).toEqual([5, 7, 0, 0, 0, 0, 0]);
	expect(waitMs(Infinity)).toBe(2 ** 31 - 1);
	expect(waitMs(1e12)).toBe(2 ** 31 - 1);
});
