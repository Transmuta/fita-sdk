/**
 * How much to send of the device's traces, chosen in Fita (`GET /v1/app?key=<public>`), without a new version of the app
 * in the store. The answer is good for 5 minutes, also across launches; past that, the next span or the app coming back
 * to the screen asks again, and the last answer of this run applies meanwhile. Without any answer, nothing is sent: the
 * request is tried again, more and more slowly.
 */

import type { Guard } from '../../shared/src/guard.ts';
import { resultOf } from '../../shared/src/transport.ts';
import type { Config } from './config.ts';
import type { Device } from './device.ts';

const FILE = 'traces';
const FRESH_MS = 5 * 60_000;
const WAIT_MS = 10_000;
const MAX_BACKOFF_MS = 60_000;

/** The fraction in Fita's answer. What cannot be read counts as off. */
export function readRate(body: unknown): number {
	const traces = (body as { traces?: unknown } | null)?.traces;
	const rate = (traces as { sample_rate?: unknown } | null | undefined)?.sample_rate;
	return typeof rate === 'number' && rate >= 0 && rate <= 1 ? rate : 0;
}

export type Settings = {
	/** Asks, unless the last answer is still good or a request is already on its way. */
	refresh(): void;
	stop(): void;
};

export type SettingsEvents = {
	/** Is the answer still of use? Without consent, nobody asks. */
	isWanted: () => boolean;
	/** Fita answered, now or up to 5 minutes ago in another launch. */
	onRate: (rate: number) => void;
	/** Fita refused the key or doesn't know the question: no use asking again in this run. */
	onRefused: () => void;
};

export function createSettings(
	c: Config,
	device: Device,
	guard: Guard,
	/** The `fetch` from before the capture. */
	ask: (url: string) => Promise<Response>,
	on: SettingsEvents
): Settings {
	let answeredAt: number | undefined;
	let started = false;
	let stopped = false;
	/** Waiting for an answer, or to try again. */
	let busy = false;
	let backoffMs = 0;
	let timer: ReturnType<typeof setTimeout> | undefined;

	const isFresh = (at: unknown): at is number => {
		const now = Date.now();
		return typeof at === 'number' && at <= now && now - at < FRESH_MS;
	};
	const later = (ms: number, fn: () => void) => void (timer = setTimeout(fn, ms));

	/** One request: the fraction, `refused`, or `undefined` when there was no answer. */
	async function request(): Promise<number | 'refused' | undefined> {
		const response = await ask(`${c.host}/v1/app?key=${encodeURIComponent(c.key)}`);
		// React Native follows a redirect: what another address says doesn't count
		if (response.url && !response.url.startsWith(`${c.host}/`)) return 'refused';
		const result = resultOf(response.status);
		if (!result.ok) return result.retry ? undefined : 'refused';
		const body = (await response.json().catch(() => null)) as unknown;
		return readRate(body);
	}

	function settle(answer: number | 'refused' | undefined): void {
		clearTimeout(timer);
		if (stopped) return;
		if (answer === undefined) {
			backoffMs = Math.min(MAX_BACKOFF_MS, backoffMs * 2 || 1000);
			later(backoffMs, send);
			return;
		}
		busy = false;
		backoffMs = 0;
		if (answer === 'refused') return void guard.run('traces', undefined, on.onRefused);
		answeredAt = Date.now();
		device.write(FILE, { key: c.key, host: c.host, at: answeredAt, rate: answer });
		guard.run('traces', undefined, () => on.onRate(answer));
	}

	function send(): void {
		if (!on.isWanted()) {
			busy = false;
			return;
		}
		let done = false;
		const once = (answer: number | 'refused' | undefined) => {
			if (done) return;
			done = true;
			settle(answer);
		};
		later(WAIT_MS, () => once(undefined));
		// inside a promise: a `fetch` that throws right away is one that did not answer
		void Promise.resolve()
			.then(request)
			.catch(() => undefined)
			.then(once);
	}

	return {
		refresh() {
			if (stopped || busy || isFresh(answeredAt)) return;
			if (!started) {
				started = true;
				const saved = device.read(FILE) as Partial<Record<string, unknown>> | null;
				if (saved?.['key'] === c.key && saved['host'] === c.host && isFresh(saved['at'])) {
					answeredAt = saved['at'];
					return on.onRate(readRate({ traces: { sample_rate: saved['rate'] } }));
				}
			}
			busy = true;
			// after what is running now: `init` comes before the app's first drawing
			later(0, send);
		},
		stop() {
			stopped = true;
			clearTimeout(timer);
		}
	};
}
