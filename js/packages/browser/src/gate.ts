/**
 * What the SDK picks up on its own waits for Fita's answer before it goes (`contract/browser.json`, `collect`): the
 * console, the error that escapes, the page view and the Web Vitals. Until the answer comes (3 s at most, in
 * `settings.ts`), each one waits in a short line; with it, what was turned off is dropped. If the page goes away
 * before the answer, what waited goes by the code. What the code asks for (`info`, `captureError`, `track`) never
 * comes through here.
 */

import { LEVELS } from '../../shared/src/options.ts';
import type { Collect } from './settings.ts';
import type { Level } from './types.ts';

/** One thing the SDK picked up on its own. */
export type Item =
	| { kind: 'console'; level: Level }
	| { kind: 'errors' }
	| { kind: 'pageviews' }
	| { kind: 'vitals' };

/** How many wait for the answer: past it, the oldest is dropped. */
const MAX_WAITING = 100;

/** Whether what applies lets the item go. */
export function allows(collect: Collect, item: Item): boolean {
	switch (item.kind) {
		case 'console':
			return (
				collect.console === 'all' ||
				(collect.console === 'warn' && LEVELS[item.level] >= LEVELS.warn)
			);
		case 'errors':
			return collect.errors;
		case 'pageviews':
			return collect.pageviews;
		case 'vitals':
			return collect.vitals;
	}
}

export class Gate {
	private readonly code: Collect;
	private settled: Collect | undefined;
	private waiting: { item: Item; run: () => void }[] = [];
	private done!: () => void;
	/** Resolved once the answer came, or the page went away. */
	private readonly answered = new Promise<void>((resolve) => (this.done = resolve));

	constructor(code: Collect) {
		this.code = code;
	}

	/**
	 * Waits for the answer, up to `timeoutMs`; without it, what waited goes by the code. For `flush`: what the SDK
	 * picked up before the answer is part of what there is to send.
	 */
	async ready(timeoutMs: number): Promise<void> {
		let timer: ReturnType<typeof setTimeout> | undefined;
		await Promise.race([
			this.answered,
			new Promise<void>((resolve) => (timer = setTimeout(resolve, timeoutMs)))
		]);
		clearTimeout(timer);
		this.leave();
	}

	/**
	 * Runs `run` if the item may go: now, after the answer, or never. Off in the code never waits; the console level
	 * of the code waits, because Fita may choose another one.
	 */
	auto(item: Item, run: () => void): void {
		if (this.code[item.kind] === false || this.code[item.kind] === 'off') return;
		if (this.settled) {
			if (allows(this.settled, item)) run();
			return;
		}
		if (this.waiting.length >= MAX_WAITING) this.waiting.shift();
		this.waiting.push({ item, run });
	}

	/** Fita answered (or gave up): what waited goes by what applies now. */
	settle(collect: Collect): void {
		if (this.settled) return;
		this.settled = collect;
		this.drain(collect);
		this.done();
	}

	/** The page is going away before the answer: what waited goes by the code. */
	leave(): void {
		if (this.settled) return;
		this.drain(this.code);
	}

	private drain(collect: Collect): void {
		const waiting = this.waiting;
		this.waiting = [];
		for (const { item, run } of waiting) if (allows(collect, item)) run();
	}
}
