// How the cost of a search is measured (contract/driver_text.json, `cost_growth`): by how the time grows with the text,
// so that a slow machine passes and a quadratic rule does not.

import { expect } from 'vitest';

/** Text in repeated pieces: `[text, times]`. */
export type Pieces = [string, number][];
export type Growth = { part: number; max_ratio: number; tries: number; max_ms: number };

export const build = (pieces: Pieces): string =>
	pieces.map(([text, times]) => text.repeat(times)).join('');

/** The time of one run, as the best of `tries`, each with enough runs for the clock to see. */
function timeOf(run: () => void, tries: number): number {
	let best = Infinity;
	for (let i = 0; i < tries; i++) {
		let runs = 0;
		const start = performance.now();
		let took = 0;
		while (took < 1) {
			run();
			runs++;
			took = performance.now() - start;
		}
		best = Math.min(best, took / runs);
	}
	return best;
}

/** How many times longer the whole text takes than one with a `part` of its repetitions. */
export function growthOf(run: (text: string) => void, input: Pieces, growth: Growth): number {
	const { part, max_ratio, tries, max_ms } = growth;
	const whole = build(input);
	const small = build(input.map(([text, times]) => [text, Math.max(1, Math.floor(times / part))]));
	let ratio = Infinity;
	for (let i = 0; i < tries && ratio > max_ratio; i++) {
		const few = timeOf(() => run(small), tries);
		const all = timeOf(() => run(whole), tries);
		expect(all).toBeLessThan(max_ms);
		ratio = Math.min(ratio, all / few);
	}
	return ratio;
}
