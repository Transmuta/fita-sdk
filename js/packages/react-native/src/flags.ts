/**
 * The flags of whoever is using the app. With consent, Fita's answer is stored on the device for 24 h; offline, the
 * fetch is retried. The exposure is sent once per flag, user and variant every 24 h.
 */

import { createGate, readAnswers, type FlagAnswer } from '../../shared/src/answers.ts';
import type { Guard } from '../../shared/src/guard.ts';
import { contextOf } from '../../shared/src/person.ts';
import { wellFormedJson } from '../../shared/src/text.ts';
import { resultOf } from '../../shared/src/transport.ts';
import type { Config } from './config.ts';
import type { Device } from './device.ts';
import { parseObject, type NativeResponse } from './native.ts';
import { USER_AGENT } from './version.ts';
import type { Visit } from './visit.ts';

const FLAGS = 'flags';
const DAY_MS = 24 * 60 * 60_000;
const MAX_BACKOFF_MS = 60_000;
const MAX_ANSWER_BYTES = 1024 * 1024;
const MAX_EXPOSED = 10_000;

export type Flags = {
	/** Asks Fita for the flags of whoever is using the app; their stored ones already apply. */
	load(): void;
	/**
	 * The user changed, or what is known of them: the flags of before no longer count for `ready`. The stored ones
	 * only apply to another user (`isOther`): the same user's were decided for the old properties.
	 */
	reload(isOther: boolean): void;
	/** The answer for this user, or `undefined` for the `fallback`. Counts the exposure. */
	decide(name: string): FlagAnswer | undefined;
	/** The variants already read (`flag.<name>`), which go in every log and error. */
	seen(): Record<string, string>;
	/** `true` when the flags arrive; `false` if the timeout ends first. */
	ready(timeoutMs: number): Promise<boolean>;
	forget(): void;
	/** The SDK is off: flags answer with what they already know, without asking or counting exposure. */
	stop(): void;
};

export type FlagEvents = {
	/** The user saw this variant. */
	onExposure(flag: string, variant: string): void;
	/** A variant already read changed. */
	onSeen(): void;
};

export function createFlags(
	c: Config,
	visit: Visit,
	device: Device,
	guard: Guard,
	on: FlagEvents
): Flags {
	let answers = new Map<string, FlagAnswer>();
	const consulted: Record<string, string> = {};
	const exposed = new Map<string, number>();
	const gate = createGate();
	// each `load` asks for a new fetch, and only one runs at a time: one for a user who already changed does not count
	let wanted = 0;
	let done = 0;
	let busy = false;
	let backoffMs = 0;
	let timer: ReturnType<typeof setTimeout> | undefined;
	let stopped = false;

	const keyOf = () => `${c.env}:${visit.who}`;

	/** One fetch. `false`: Fita did not answer, and it should be retried. */
	async function fetchAnswers(generation: number): Promise<boolean> {
		const key = keyOf();
		const context = contextOf({ ...visit.person, id: visit.who }, 'app');
		const raw = await device.call(undefined, (n) =>
			n.send(
				`${c.host}/v1/flags`,
				JSON.stringify({
					authorization: `Bearer ${c.key}`,
					'content-type': 'application/json',
					'user-agent': USER_AGENT
				}),
				wellFormedJson(JSON.stringify({ env: c.env, context })),
				MAX_ANSWER_BYTES
			)
		);
		const { status, body } = parseObject<NativeResponse>(raw, { status: 0 });
		const result = resultOf(status);
		if (!result.ok) {
			if (result.retry) return false;
			if (status === 401 || status === 403)
				guard.warn(
					'flags',
					`the flags were rejected (${status}): check the public key and the plan.`
				);
			else if (result.code === 'redirect')
				guard.warn(
					'flags',
					`the host answered with a redirect (${status}), which the SDK does not follow; check the host.`
				);
			return true;
		}
		// the user changed in the meantime: the new request applies
		if (stopped || generation !== wanted || key !== keyOf()) return true;
		answers = readAnswers(parseObject<{ flags?: unknown }>(body, {}).flags);
		if (visit.consented)
			device.write(FLAGS, { key, at: Date.now(), flags: Object.fromEntries(answers) });
		gate.open();
		return true;
	}

	async function run(): Promise<void> {
		if (busy || stopped || c.dryRun || timer || wanted === done) return;
		busy = true;
		const generation = wanted;
		const answered = await fetchAnswers(generation).catch(() => false);
		busy = false;
		if (stopped) return;
		if (answered) {
			done = generation;
			backoffMs = 0;
			void run();
			return;
		}
		backoffMs = Math.min(MAX_BACKOFF_MS, backoffMs ? backoffMs * 2 : 1000);
		timer = setTimeout(() => {
			timer = undefined;
			void run();
		}, backoffMs);
	}

	/** This user's stored flags already apply, for up to 24 h. */
	function useSaved(): void {
		const saved = device.read(FLAGS) as { key?: unknown; at?: unknown; flags?: unknown } | null;
		const now = Date.now();
		if (saved?.key !== keyOf() || typeof saved.at !== 'number') return;
		if (now - saved.at >= DAY_MS || now < saved.at) return;
		answers = readAnswers(saved.flags);
		gate.open();
	}

	function load(saved = true): void {
		if (saved && visit.consented) useSaved();
		wanted++;
		if (timer) {
			// the user changed: fetch now, without waiting for the rest of the backoff
			clearTimeout(timer);
			timer = undefined;
			backoffMs = 0;
		}
		void run();
	}

	function expose(name: string, variant: string): void {
		const key = `${name}\u0000${visit.who}\u0000${variant}`;
		const now = Date.now();
		const last = exposed.get(key);
		if (!visit.consented || (last !== undefined && now - last <= DAY_MS && now >= last)) return;
		if (exposed.size > MAX_EXPOSED) exposed.clear();
		exposed.set(key, now);
		on.onExposure(name, variant);
	}

	return {
		load: () => load(),
		reload(isOther) {
			gate.shut();
			load(isOther);
		},
		decide(name) {
			const answer = answers.get(name);
			if (!answer || stopped) return answer;
			const tag = `flag.${name}`;
			const changed = consulted[tag] !== answer.variant;
			consulted[tag] = answer.variant;
			if (changed) on.onSeen();
			expose(name, answer.variant);
			return answer;
		},
		seen: () => consulted,
		ready(timeoutMs) {
			if (gate.isOpen()) return Promise.resolve(true);
			return c.dryRun || stopped ? Promise.resolve(false) : gate.wait(timeoutMs);
		},
		forget: () => void device.remove(FLAGS),
		stop() {
			stopped = true;
			clearTimeout(timer);
		}
	};
}
