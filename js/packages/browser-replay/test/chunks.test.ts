import { describe, expect, it } from 'vitest';
import { pack } from '../src/chunks.ts';

// "compresses" to half the size: enough to check the split
const half = (text: string) => Promise.resolve(new Uint8Array(Math.ceil(text.length / 2)));
const event = (n: number, size: number) => ({
	type: 3,
	timestamp: n,
	data: { s: 'x'.repeat(size) }
});
const envelope = { session_id: 's', visitor_id: 'v', seq: 0 };

describe('pack', () => {
	it('a chunk that fits goes whole', async () => {
		const out = await pack(envelope, [event(1, 10), event(2, 10)], 1_000, half);
		expect(out).toHaveLength(1);
		expect(out[0]!.events).toHaveLength(2);
	});

	it('what goes over the compressed limit is split into chunks that fit, in order', async () => {
		const events = Array.from({ length: 8 }, (_, i) => event(i, 400));
		const out = await pack(envelope, events, 1_000, half);
		expect(out.length).toBeGreaterThan(1);
		expect(out.flatMap((c) => c.events.map((e) => e.timestamp))).toEqual([0, 1, 2, 3, 4, 5, 6, 7]);
		for (const c of out) expect(c.body.byteLength).toBeLessThanOrEqual(1_000);
	});

	it('a single event over the limit is not sent (a huge page), and the rest is', async () => {
		const out = await pack(envelope, [event(1, 5_000), event(2, 10)], 1_000, half);
		expect(out.flatMap((c) => c.events.map((e) => e.timestamp))).toEqual([2]);
	});

	it('the snapshot alone goes in a larger chunk, up to its own limit', async () => {
		const out = await pack(envelope, [event(1, 3_000), event(2, 10)], 1_000, half, 4_000);
		expect(out.map((c) => c.events.map((e) => e.timestamp))).toEqual([[1], [2]]);
	});

	it('page text with half an emoji does not break the chunk', async () => {
		const texts: string[] = [];
		const keep = (text: string) => (texts.push(text), half(text));
		await pack(envelope, [{ type: 3, timestamp: 1, data: { s: 'hi \ud83d' } }], 1_000, keep);
		expect(JSON.parse(texts[0]!).events[0].data.s).toBe('hi \ufffd');
	});
});
