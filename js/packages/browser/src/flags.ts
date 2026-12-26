/**
 * The flags of whoever is on the page. With consent, Fita's answer is stored on the device for 24 h, and the
 * exposure is sent once per flag, user and variant in each visit, even when the page changes.
 */

import { createGate, readAnswers, type FlagAnswer } from '../../shared/src/answers.ts';
import type { Guard } from '../../shared/src/guard.ts';
import { contextOf } from '../../shared/src/person.ts';
import { attempt } from '../../shared/src/safe.ts';
import { localStore, readJson, writeJson } from '../../shared/src/store.ts';
import { wellFormedJson } from '../../shared/src/text.ts';
import type { Config } from './config.ts';
import { forget, type Visit } from './visit.ts';

const FLAGS = 'fita_flags';
const EXPOSED = 'fita_exposed';
const TTL_MS = 24 * 60 * 60_000;
const MAX_EXPOSED = 500;

export type Flags = {
	/** Asks Fita for the flags of whoever is on the page; their stored ones already apply. */
	load(): void;
	/**
	 * The user changed, or what is known of them: theirs have not arrived yet. The stored ones only apply to another
	 * user (`isOther`): the same user's were decided for the old properties.
	 */
	reload(isOther: boolean): void;
	/** The answer for this user, or `undefined` for the `fallback`. Counts the exposure. */
	decide(name: string): FlagAnswer | undefined;
	/** The variants already read (`flag.<name>`), which go in every log and error. */
	seen(): Record<string, string>;
	/** `true` when the flags arrive; `false` if the timeout ends first. */
	ready(timeoutMs: number): Promise<boolean>;
	forget(): void;
	/** The SDK is off: flags answer with what they already know, without counting exposure. */
	stop(): void;
};

export function createFlags(
	c: Config,
	visit: Visit,
	ask: typeof fetch,
	guard: Guard,
	onExposure: (flag: string, variant: string) => void
): Flags {
	// what the server decided (`bootstrap`) applies at once, until Fita's answer replaces it
	let answers = new Map<string, FlagAnswer>(c.bootstrap);
	const consulted: Record<string, string> = {};
	const gate = createGate();
	if (answers.size) gate.open();
	// the ones already exposed in this visit: in memory and on the device
	let exposed = new Set<string>();
	let exposedIn = '';
	let stopped = false;

	// only the latest question's answer applies: the user, or what is known of them, may have changed meanwhile
	let asked = 0;

	const keyOf = () => `${c.env}:${visit.who}`;

	function remembered(key: string): void {
		const saved = readJson(localStore(), FLAGS) as {
			key: string;
			at: number;
			flags: unknown;
		} | null;
		if (saved?.key !== key || !(Date.now() - saved.at < TTL_MS)) return;
		answers = readAnswers(saved.flags);
		gate.open();
	}

	function load(saved = true): void {
		if (c.dryRun || stopped) return;
		const key = keyOf();
		const turn = ++asked;
		// the device's answers are older than the server's of this very page
		if (saved && visit.consented && !c.bootstrap.size) remembered(key);
		const context = contextOf({ ...visit.person, id: visit.who });
		const body = attempt(() => JSON.stringify({ env: c.env, context }), undefined);
		if (body === undefined) return;
		ask(`${c.host}/v1/flags`, {
			method: 'POST',
			headers: { authorization: `Bearer ${c.key}`, 'content-type': 'application/json' },
			body: wellFormedJson(body),
			redirect: 'error'
		})
			.then(async (response) => {
				if (!response.ok) {
					if (response.status === 401 || response.status === 403)
						guard.warn(
							'flags',
							`the flags were rejected (${response.status}): check the public key and the plan.`
						);
					return;
				}
				const { flags } = (await response.json()) as { flags?: unknown };
				if (stopped || turn !== asked || keyOf() !== key) return;
				answers = readAnswers(flags);
				if (visit.consented)
					writeJson(localStore(), FLAGS, {
						key,
						at: Date.now(),
						flags: Object.fromEntries(answers)
					});
				// ready only once the flags arrive: on failure, ready waits for the timeout and says false
				gate.open();
			})
			.catch(() => {});
	}

	/** The exposures already sent in this visit, from the device; the ones from another visit do not count. */
	function loadExposed(): void {
		if (exposedIn === visit.sessionId) return;
		exposedIn = visit.sessionId;
		const saved = (visit.consented ? readJson(localStore(), EXPOSED) : null) as {
			session: string;
			keys: unknown;
		} | null;
		const keys = saved?.session === exposedIn && Array.isArray(saved.keys) ? saved.keys : [];
		exposed = new Set(keys.filter((k): k is string => typeof k === 'string').slice(-MAX_EXPOSED));
	}

	function expose(name: string, variant: string): void {
		loadExposed();
		const key = `${name}\u0000${visit.who}\u0000${variant}`;
		if (!visit.consented || exposed.has(key)) return;
		exposed.add(key);
		writeJson(localStore(), EXPOSED, {
			session: exposedIn,
			keys: [...exposed].slice(-MAX_EXPOSED)
		});
		onExposure(name, variant);
	}

	return {
		load: () => load(),
		reload(isOther) {
			gate.shut();
			load(isOther);
		},
		decide(name) {
			const answer = answers.get(name);
			if (!answer) return undefined;
			consulted[`flag.${name}`] = answer.variant;
			if (!stopped) expose(name, answer.variant);
			return answer;
		},
		seen: () => consulted,
		ready(timeoutMs) {
			if (gate.isOpen()) return Promise.resolve(true);
			return c.dryRun || stopped ? Promise.resolve(false) : gate.wait(timeoutMs);
		},
		forget() {
			forget(FLAGS);
			forget(EXPOSED);
		},
		stop() {
			stopped = true;
		}
	};
}
