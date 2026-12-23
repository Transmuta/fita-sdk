/**
 * Flags on the server: the rules come from Fita every so often, stay in memory, and the decision is made here, at
 * once. With Fita unreachable, the last rules that arrived apply.
 */

import { createHash } from 'node:crypto';

import {
	citesCohort,
	evaluate,
	type Decision,
	type FlagContext,
	type FlagRules
} from '../../shared/src/flags.ts';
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
		scope: Scope | undefined
	): (Decision & { kind: string | undefined }) | undefined;
	/**
	 * Every flag decided for the user, as the browser takes them (`bootstrap`), without counting exposure. `browser`
	 * keeps only those Fita marks for the browser (`client_side`); a server that doesn't say which ones gives none.
	 */
	decideAll(scope: Scope | undefined, browser: boolean): Record<string, Decision>;
	/** Starts fetching the rules, and repeats at the interval. */
	start(): void;
	/** Waits for the rules for up to `timeoutMs`: `true` if they arrived. */
	ready(timeoutMs: number): Promise<boolean>;
	/** Stops fetching. The rules stay: the flag keeps answering with the last ones. */
	stop(): void;
};

const sha256 = (text: string): Uint8Array => createHash('sha256').update(text, 'utf8').digest();

function isFlagRules(value: unknown): value is FlagRules {
	if (typeof value !== 'object' || value === null) return false;
	const f = value as Record<string, unknown>;
	return (
		typeof f['key'] === 'string' &&
		typeof f['fallback'] === 'string' &&
		typeof f['on'] === 'boolean' &&
		Array.isArray(f['variants']) &&
		Array.isArray(f['rules'])
	);
}

function contextOf(scope: Scope | undefined): FlagContext {
	if (!scope) return {};
	const { id, email, company } = scope.user;
	return { id, ...(email ? { email } : {}), ...(company ? { company } : {}) };
}

/** Lets go of the connection of a response whose body doesn't matter. */
const discard = (response: Response): void => void response.body?.cancel().catch(() => {});

/**
 * Only the API can answer the "cohort" rule: its answer is valid for 60 s, and until it arrives the flag decides
 * without the cohort (the cohort rule doesn't match). After `close` nobody else is asked about, and what is already
 * known applies.
 */
function createCohorts(c: Config, network: Network) {
	const answers = new Map<string, { at: number; flags: Record<string, Decision> }>();
	const asking = new Set<string>();
	let stopped = false;

	function ask(id: string, context: FlagContext): void {
		const body = attempt(() => wellFormedJson(JSON.stringify({ env: c.env, context })), undefined);
		if (body === undefined) return;
		asking.add(id);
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
				answers.set(id, { at: Date.now(), flags: flags ?? {} });
			})
			.catch(() => {})
			.finally(() => asking.delete(id));
	}

	return {
		answer(flag: FlagRules, context: FlagContext): Decision | undefined {
			const id = typeof context.id === 'string' ? context.id : '';
			if (!id) return undefined;
			const cached = answers.get(id);
			const fresh = cached !== undefined && cached.at > Date.now() - COHORT_TTL_MS;
			if (!fresh && !stopped && !asking.has(id) && asking.size < MAX_ASKING) ask(id, context);
			return cached?.flags[flag.key];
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
	/** The user saw this variant: once per flag and user every 24 h. */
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
			const { flags } = (await response.json()) as { flags?: unknown };
			const valid = Array.isArray(flags) ? flags.filter(isFlagRules) : [];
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
		const key = `${name}\u0000${id}`;
		const now = Date.now();
		if ((exposures.get(key) ?? 0) >= now - EXPOSURE_TTL_MS) return;
		if (exposures.size > MAX_EXPOSURES) exposures.clear();
		exposures.set(key, now);
		onExposure(name, variant, id);
	}

	return {
		decide(name, scope) {
			const flag = rules.get(name);
			if (!flag) return undefined;
			const context = contextOf(scope);
			const decision =
				(citesCohort(flag) && cohorts.answer(flag, context)) || evaluate(sha256, flag, context);
			if (scope) scope.flags[name] = decision.variant;
			traced((t) => t.onFlag(name, decision.variant));
			if (scope) expose(name, decision.variant, scope.user.id);
			return { ...decision, kind: flag.kind };
		},
		decideAll(scope, browser) {
			const all = [...rules.values()];
			const marked = (flag: FlagRules) => (flag as { client_side?: unknown }).client_side;
			if (browser && all.length && all.every((flag) => marked(flag) === undefined)) {
				guard.warn(
					'getAllFlags:browser',
					"this Fita doesn't say which flags the browser may see: getAllFlags({ browser: true }) gives none, so no flag meant for the server shows in the page."
				);
				return {};
			}
			const context = contextOf(scope);
			const out: Record<string, Decision> = {};
			for (const flag of all) {
				if (browser && marked(flag) !== true) continue;
				const decision =
					(citesCohort(flag) && cohorts.answer(flag, context)) || evaluate(sha256, flag, context);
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
