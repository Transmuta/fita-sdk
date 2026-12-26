/**
 * Flags on the server: the rules come from Fita every so often, stay in memory, and the decision is made here, at
 * once. With Fita unreachable, the last rules that arrived apply.
 */

import { createHash } from 'node:crypto';

import {
	citesCohort,
	evaluate,
	readRules,
	RULES_SCHEMA_WARNING,
	type Decision,
	type FlagContext,
	type FlagRules
} from '../../shared/src/flags.ts';
import { contextOf } from '../../shared/src/person.ts';
import { attempt } from '../../shared/src/safe.ts';
import { wellFormedJson } from '../../shared/src/text.ts';
import { waitMs } from '../../shared/src/transport.ts';
import { traced } from './bridge.ts';
import type { Config } from './config.ts';
import type { Guard } from './guard.ts';
import { USER_AGENT, type Network } from './network.ts';
import type { Scope } from './scope.ts';

const EXPOSURE_TTL_MS = 24 * 60 * 60_000;
const COHORT_TTL_MS = 60_000;
const MAX_BACKOFF_MS = 5 * 60_000;
// the memory caps: past them, start over empty (a repeated exposure and an extra question do no harm)
const MAX_EXPOSURES = 50_000;
const MAX_COHORTS = 10_000;
const MAX_ASKING = 100;

export type Flags = {
	/** The user's variant, with the kind of flag, or `undefined` without its rule. */
	decide(
		name: string,
		scope: Scope | undefined,
		/** The device the request came from, for whom the app didn't say one. */
		device?: string
	): (Decision & { kind: string | undefined }) | undefined;
	/**
	 * Every flag decided for the user, as the browser takes them (`bootstrap`), without counting exposure. `browser`
	 * keeps only those Fita marks for the browser (`client_side`); a server that doesn't say which ones gives none.
	 */
	decideAll(scope: Scope | undefined, browser: boolean, device?: string): Record<string, Decision>;
	/** Starts fetching the rules, and repeats at the interval. */
	start(): void;
	/** Waits for the rules for up to `timeoutMs`: `true` if they arrived. */
	ready(timeoutMs: number): Promise<boolean>;
	/** Stops fetching. The rules stay: the flag keeps answering with the last ones. */
	stop(): void;
};

const sha256 = (text: string): Uint8Array => createHash('sha256').update(text, 'utf8').digest();

/** Lets go of the connection of a response whose body doesn't matter. */
const discard = (response: Response): void => void response.body?.cancel().catch(() => {});

/** What Fita said of a user's cohorts; not `known`, while the answer hasn't arrived. */
type CohortAnswer = { known: boolean; decision: Decision | undefined };

/**
 * Only the API can answer the "cohort" rule: its answer is valid for 60 s, and until it arrives the flag decides
 * without the cohort (the cohort rule doesn't match). After `close` nobody else is asked about, and what is already
 * known applies.
 */
function createCohorts(c: Config, network: Network) {
	const answers = new Map<string, { at: number; flags: Record<string, Decision> }>();
	const asking = new Set<string>();
	let stopped = false;

	function ask(key: string, context: FlagContext): void {
		const body = attempt(() => wellFormedJson(JSON.stringify({ env: c.env, context })), undefined);
		if (body === undefined) return;
		asking.add(key);
		network
			.ask(`${c.host}/v1/flags`, {
				method: 'POST',
				headers: { authorization: `Bearer ${c.key.value}`, 'content-type': 'application/json' },
				body
			})
			.then(async (response) => {
				if (!response.ok) return;
				const { flags } = (await response.json()) as { flags?: Record<string, Decision> };
				if (answers.size > MAX_COHORTS) answers.clear();
				answers.set(key, { at: Date.now(), flags: flags ?? {} });
			})
			.catch(() => {})
			.finally(() => asking.delete(key));
	}

	return {
		answer(flag: FlagRules, context: FlagContext): CohortAnswer {
			const id = typeof context.id === 'string' ? context.id : '';
			if (!id) return { known: true, decision: undefined };
			// the answer is for the whole context: the same user on another plan or device may get another one
			const key = attempt(() => JSON.stringify(context), id);
			const cached = answers.get(key);
			const fresh = cached !== undefined && cached.at > Date.now() - COHORT_TTL_MS;
			if (!fresh && !stopped && !asking.has(key) && asking.size < MAX_ASKING) ask(key, context);
			return { known: cached !== undefined, decision: cached?.flags[flag.key] };
		},
		stop() {
			stopped = true;
		}
	};
}

export function createFlags(
	c: Config,
	network: Network,
	guard: Guard,
	/** The user saw this variant: once per flag, user and variant every 24 h. */
	onExposure: (flag: string, variant: string, personId: string) => void
): Flags {
	const cohorts = createCohorts(c, network);
	const exposures = new Map<string, number>();
	let rules = new Map<string, FlagRules>();
	let etag: string | null = null;
	let loaded = false;
	const waiters: (() => void)[] = [];
	let backoffMs = 0;
	let timer: ReturnType<typeof setTimeout> | undefined;
	let stopped = false;

	function schedule(ms: number): void {
		if (stopped) return;
		clearTimeout(timer);
		timer = setTimeout(() => void load(), ms);
		timer.unref();
	}

	/** Fetches the rules once. Returns how long until the next fetch. */
	async function fetchRules(): Promise<number> {
		const response = await network.ask(
			`${c.host}/v1/flags/rules?env=${encodeURIComponent(c.env)}`,
			{
				headers: {
					authorization: `Bearer ${c.key.value}`,
					'user-agent': USER_AGENT,
					...(etag ? { 'if-none-match': etag } : {})
				}
			}
		);
		if (response.ok) {
			const valid = readRules(await response.json());
			if (valid === undefined) {
				// a shape this SDK doesn't know: the last rules stay, and without the ETag, so that the next answer
				// comes whole and not a 304 that keeps these out
				guard.warn('flags:schema', RULES_SCHEMA_WARNING);
				return c.flagsIntervalMs * (0.9 + Math.random() * 0.2);
			}
			rules = new Map(valid.map((flag) => [flag.key, flag]));
			etag = response.headers.get('etag');
		} else {
			discard(response);
			if (response.status === 401 || response.status === 403) {
				guard.refused('flags')(response.status, 'flags');
				return MAX_BACKOFF_MS;
			}
			// 304: the ones in memory are the current ones
			if (response.status !== 304) throw new Error(`http ${response.status}`);
		}
		backoffMs = 0;
		loaded = true;
		for (const wake of waiters.splice(0)) wake();
		// ±10%, so that processes started together don't ask together
		return c.flagsIntervalMs * (0.9 + Math.random() * 0.2);
	}

	async function load(): Promise<void> {
		if (stopped) return;
		try {
			schedule(await fetchRules());
		} catch {
			backoffMs = Math.min(MAX_BACKOFF_MS, backoffMs ? backoffMs * 2 : 1000);
			schedule(backoffMs);
		}
	}

	function expose(name: string, variant: string, id: string): void {
		const key = `${name}\u0000${id}\u0000${variant}`;
		const now = Date.now();
		if ((exposures.get(key) ?? 0) >= now - EXPOSURE_TTL_MS) return;
		if (exposures.size > MAX_EXPOSURES) exposures.clear();
		exposures.set(key, now);
		onExposure(name, variant, id);
	}

	/** The decision, and whether it is the one that stays: not yet, while Fita hasn't said the user's cohorts. */
	function decideOne(
		flag: FlagRules,
		context: FlagContext
	): { decision: Decision; final: boolean } {
		const cohort = citesCohort(flag) ? cohorts.answer(flag, context) : undefined;
		return {
			decision: cohort?.decision ?? evaluate(sha256, flag, context),
			final: cohort?.known ?? true
		};
	}

	return {
		decide(name, scope, device) {
			const flag = rules.get(name);
			if (!flag) return undefined;
			const { decision, final } = decideOne(flag, contextOf(scope?.user, device));
			if (scope) scope.flags[name] = decision.variant;
			traced((t) => t.onFlag(name, decision.variant));
			// an answer that is about to change doesn't count: the experiment would keep the user in the wrong variant
			if (scope && final) expose(name, decision.variant, scope.user.id);
			return { ...decision, kind: flag.kind };
		},
		decideAll(scope, browser, device) {
			const all = [...rules.values()];
			const marked = (flag: FlagRules) => (flag as { client_side?: unknown }).client_side;
			if (browser && all.length && all.every((flag) => marked(flag) === undefined)) {
				guard.warn(
					'getBrowserFlags',
					"this Fita doesn't say which flags the browser may see: getBrowserFlags() gives none, so no flag meant for the server shows in the page."
				);
				return {};
			}
			const context = contextOf(scope?.user, device);
			const out: Record<string, Decision> = {};
			for (const flag of all) {
				if (browser && marked(flag) !== true) continue;
				const { decision } = decideOne(flag, context);
				out[flag.key] = { variant: decision.variant, value: decision.value };
			}
			return out;
		},
		start: () => void load(),
		ready(timeoutMs) {
			if (loaded) return Promise.resolve(true);
			if (c.dryRun || stopped) return Promise.resolve(false);
			return new Promise((resolve) => {
				// the wait holds the process: in a script, what waits here is the app's `await`
				const t = setTimeout(() => resolve(loaded), waitMs(timeoutMs));
				waiters.push(() => {
					clearTimeout(t);
					resolve(true);
				});
			});
		},
		stop() {
			stopped = true;
			cohorts.stop();
			clearTimeout(timer);
		}
	};
}
