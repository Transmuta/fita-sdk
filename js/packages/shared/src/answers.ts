/**
 * Flags on a device (the browser and the phone): Fita decides, and all that is kept here is its answer for the user
 * (`POST /v1/flags`). The server is another matter: there the SDK decides, using the rules (`flags.ts`).
 */

import { waitMs } from './transport.ts';

export type FlagAnswer = { variant: string; value: string };

/**
 * The answers, from Fita or from what was stored on the device, read with care: one that doesn't have the expected
 * shape is left out. A `Map`, not an object: in an object, a flag called `constructor` would always exist.
 */
export function readAnswers(raw: unknown): Map<string, FlagAnswer> {
	const out = new Map<string, FlagAnswer>();
	if (!raw || typeof raw !== 'object') return out;
	for (const [name, answer] of Object.entries(raw as Record<string, unknown>)) {
		const { variant, value } = (answer ?? {}) as { variant?: unknown; value?: unknown };
		if (typeof variant === 'string')
			out.set(name, { variant, value: typeof value === 'string' ? value : '' });
	}
	return out;
}

export type Gate = {
	/** The flags have arrived: whoever was waiting goes on. */
	open(): void;
	/** The user changed: their flags haven't arrived yet. */
	shut(): void;
	isOpen(): boolean;
	/** `true` when the flags arrive; `false` if the timeout runs out first. */
	wait(timeoutMs: number): Promise<boolean>;
};

/** The wait behind `ready`. */
export function createGate(): Gate {
	let opened = false;
	const waiters: (() => void)[] = [];
	return {
		open() {
			opened = true;
			for (const wake of waiters.splice(0)) wake();
		},
		shut() {
			opened = false;
		},
		isOpen: () => opened,
		wait: (timeoutMs) =>
			new Promise((resolve) => {
				const timer = setTimeout(() => resolve(opened), waitMs(timeoutMs));
				waiters.push(() => {
					clearTimeout(timer);
					resolve(true);
				});
			})
	};
}
