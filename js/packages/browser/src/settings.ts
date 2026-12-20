/**
 * What was chosen in Fita for the site (`GET /v1/browser?key=<public>`): how much to record and how much to
 * measure, without deploying the site again. The answer stays in the browser's cache for 5 minutes: it is one
 * request per visit, not one per page.
 *
 * Who wins (`contract/browser.json`): off on either side is off; what was chosen in Fita wins over the code;
 * what nobody chose (`null`) stays with the code. Without an answer, the code applies, and browser traces
 * stay off.
 */

import type { Config } from './config.ts';

/** How long to wait for the answer before only the code applies. */
const WAIT_MS = 3000;

export type Settings = {
	replay: {
		enabled: boolean;
		sampleRate: number | undefined;
		onError: number | undefined;
		/** Where to record, chosen in Fita (`contract/browser.json`, `replay_pages`): read by the recording. */
		pages: string[];
		ignorePages: string[];
	};
	traces: number;
};

const rate = (value: unknown): number | undefined =>
	typeof value === 'number' && value >= 0 && value <= 1 ? value : undefined;

/** The paths as they came: `@fita-sh/browser-replay` reads them with care. */
const strings = (value: unknown): string[] =>
	Array.isArray(value)
		? value.filter((item): item is string => typeof item === 'string').slice(0, 20)
		: [];

const object = (value: unknown): Record<string, unknown> =>
	value && typeof value === 'object' ? (value as Record<string, unknown>) : {};

/** Fita's answer, read with care: anything unexpected counts as not chosen. */
export function readSettings(body: unknown): Settings {
	const replay = object(object(body)['replay']);
	return {
		replay: {
			enabled: replay['enabled'] !== false,
			sampleRate: rate(replay['sample_rate']),
			onError: rate(replay['on_error']),
			pages: strings(replay['pages']),
			ignorePages: strings(replay['ignore_pages'])
		},
		traces: rate(object(object(body)['traces'])['sample_rate']) ?? 0
	};
}

/**
 * Asks Fita. `onAnswer` is called once, with `null` if the answer does not come in time. Returns how to give up: after
 * that, it is no longer called.
 */
export function askSettings(
	c: Config,
	ask: typeof fetch,
	onAnswer: (settings: Settings | null) => void
): () => void {
	let done = false;
	const settle = (answer: Settings | null) => {
		if (done) return;
		done = true;
		clearTimeout(late);
		onAnswer(answer);
	};
	const late = setTimeout(() => settle(null), WAIT_MS);
	// without a header of our own, the browser sends no preflight (CORS)
	ask(`${c.host}/v1/browser?key=${encodeURIComponent(c.key)}`, {
		credentials: 'omit',
		redirect: 'error'
	})
		.then(async (response) => settle(response.ok ? readSettings(await response.json()) : null))
		.catch(() => settle(null));
	return () => {
		done = true;
		clearTimeout(late);
	};
}
