import { afterEach, describe, expect, test, vi } from 'vitest';

import { SavedLane } from '../src/saved-lane.ts';
import type { SendResult } from '../src/transport.ts';

afterEach(() => vi.useRealTimers());

describe('the queue stored on the device (phone)', () => {
	test('snapshot e restore: what was stored comes back at the front, what is past its maximum age is left out', async () => {
		const sent: string[][] = [];
		let changes = 0;
		const lane = new SavedLane({
			maxItems: 10,
			maxBytes: 1024,
			maxBuffer: 4096,
			intervalMs: 1000,
			maxAgeMs: 60_000,
			send: async (items) => (sent.push(items), { ok: true }),
			onRefused: () => {},
			onChange: () => changes++
		});
		lane.push('"new"', 1);
		expect(changes).toBe(1);
		expect(lane.snapshot()).toEqual([['"new"', 1, expect.any(Number)]]);
		lane.restore([
			['"stored"', 3, Date.now() - 1000],
			['"old"', 1, Date.now() - 120_000],
			['not an item', 'x'],
			'garbage'
		]);
		expect(await lane.flush(1000)).toBe(true);
		expect(sent).toEqual([['"stored"', '"new"']]);
		expect(lane.snapshot()).toEqual([]);
	});

	test('what passed its maximum age waiting in the queue leaves without being sent', async () => {
		vi.useFakeTimers();
		const sent: string[][] = [];
		const results: SendResult[] = [{ ok: false, retry: true }];
		const l = new SavedLane({
			maxItems: 3,
			maxBytes: 1000,
			maxBuffer: 10_000,
			intervalMs: 1000,
			maxAgeMs: 1500,
			send: async (items) => (sent.push(items), results.shift() ?? { ok: true }),
			onRefused: () => {},
			onChange: () => {}
		});
		l.push('"old"', 1);
		await vi.advanceTimersByTimeAsync(1000);
		expect(sent).toEqual([['"old"']]);
		l.push('"new"', 1);
		await vi.advanceTimersByTimeAsync(1000);
		expect(sent[1]).toEqual(['"new"']);
		expect(l.size).toBe(0);
	});
});
