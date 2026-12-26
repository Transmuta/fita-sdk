/**
 * Flags on the edge: the same rules and the same decision as on Node (contract/flags.json), with the SHA-256 that
 * runs anywhere (`shared/src/sha256.ts`). A worker's timers don't outlive its request, so the rules are fetched on
 * demand: the first `flag` (or `ready`) asks, and after `flagsIntervalMs` the next one asks again, in the background,
 * while the ones in memory keep answering. Each fetch is handed to `background` (the request's `waitUntil`), so the
 * runtime doesn't cut it.
 */

import {
	citesCohort,
	evaluate,
	readRules,
	RULES_SCHEMA_WARNING,
	type Decision,
	type FlagContext,
	type FlagRules
} from '../../shared/src/flags.ts';
import { sha256 } from '../../shared/src/sha256.ts';
import { contextOf, type Traits } from '../../shared/src/person.ts';
import { attempt } from '../../shared/src/safe.ts';
import { wellFormedJson } from '../../shared/src/text.ts';
import { waitMs } from '../../shared/src/transport.ts';
import type { Config } from './config.ts';

const EXPOSURE_TTL_MS = 24 * 60 * 60_000;
const COHORT_TTL_MS = 60_000;
const MAX_BACKOFF_MS = 5 * 60_000;
const MAX_EXPOSURES = 50_000;
const MAX_COHORTS = 10_000;
const MAX_ASKING = 100;

export type FlagUser = { id: string } & Traits;

export type Flags = {
	decide(
		name: string,
		user: FlagUser | undefined
	): (Decision & { kind: string | undefined }) | undefined;
	ready(timeoutMs: number): Promise<boolean>;
};

type Ask = (url: string, init: RequestInit) => Promise<Response>;

const discard = (response: Response): void => void response.body?.cancel().catch(() => {});

export function createFlags(
	c: Config,
	ask: Ask,
	background: (work: Promise<unknown>) => void,
	onRefused: (status: number) => void,
	/** A warning for the app, once per topic. */
	warn: (topic: string, message: string) => void,
	/** The user saw this variant: once per flag, user and variant every 24 h. */
	onExposure: (flag: string, variant: string, personId: string) => void
): Flags {
	const exposures = new Map<string, number>();
	const cohorts = new Map<string, { at: number; flags: Record<string, Decision> }>();
	const asking = new Set<string>();
	let rules = new Map<string, FlagRules>();
	let etag: string | null = null;
	let loaded = false;
	let nextAt = 0;
	let backoffMs = 0;
	let inFlight: Promise<void> | undefined;
	const auth = { authorization: `Bearer ${c.key.value}` };

	async function fetchRules(): Promise<void> {
		const response = await ask(`${c.host}/v1/flags/rules?env=${encodeURIComponent(c.env)}`, {
			headers: { ...auth, ...(etag ? { 'if-none-match': etag } : {}) }
		});
		if (response.ok) {
			const valid = readRules(await response.json());
			if (valid === undefined) {
				// a shape this SDK doesn't know: the last rules stay, and without the ETag, so that the next answer
				// comes whole and not a 304 that keeps these out
				warn('flags:schema', RULES_SCHEMA_WARNING);
				nextAt = Date.now() + c.flagsIntervalMs * (0.9 + Math.random() * 0.2);
				return;
			}
			rules = new Map(valid.map((flag) => [flag.key, flag]));
			etag = response.headers.get('etag');
		} else {
			discard(response);
			if (response.status === 401 || response.status === 403) {
				onRefused(response.status);
				nextAt = Date.now() + MAX_BACKOFF_MS;
				return;
			}
			if (response.status !== 304) throw new Error(`http ${response.status}`);
		}
		backoffMs = 0;
		loaded = true;
		// ±10%, so that isolates started together don't ask together
		nextAt = Date.now() + c.flagsIntervalMs * (0.9 + Math.random() * 0.2);
	}

	/** Fetches the rules if it is time, once at a time. */
	function refresh(): Promise<void> {
		if (c.dryRun) return Promise.resolve();
		if (inFlight || Date.now() < nextAt) return inFlight ?? Promise.resolve();
		inFlight = fetchRules()
			.catch(() => {
				backoffMs = Math.min(MAX_BACKOFF_MS, backoffMs ? backoffMs * 2 : 1000);
				nextAt = Date.now() + backoffMs;
			})
			.finally(() => {
				inFlight = undefined;
			});
		background(inFlight);
		return inFlight;
	}

	// Only the API answers the "cohort" rule: valid for 60 s, and until it arrives the flag decides without it.
	function cohortAnswer(
		flag: FlagRules,
		context: FlagContext
	): { known: boolean; decision: Decision | undefined } {
		const id = typeof context.id === 'string' ? context.id : '';
		if (!id) return { known: true, decision: undefined };
		// the answer is for the whole context: the same user on another plan or device may get another one
		const key = attempt(() => JSON.stringify(context), id);
		const cached = cohorts.get(key);
		const fresh = cached !== undefined && cached.at > Date.now() - COHORT_TTL_MS;
		if (!fresh && !asking.has(key) && asking.size < MAX_ASKING) {
			const body = attempt(
				() => wellFormedJson(JSON.stringify({ env: c.env, context })),
				undefined
			);
			if (body !== undefined) {
				asking.add(key);
				background(
					ask(`${c.host}/v1/flags`, {
						method: 'POST',
						headers: { ...auth, 'content-type': 'application/json' },
						body
					})
						.then(async (response) => {
							if (!response.ok) return discard(response);
							const { flags } = (await response.json()) as { flags?: Record<string, Decision> };
							if (cohorts.size > MAX_COHORTS) cohorts.clear();
							cohorts.set(key, { at: Date.now(), flags: flags ?? {} });
						})
						.catch(() => {})
						.finally(() => asking.delete(key))
				);
			}
		}
		return { known: cached !== undefined, decision: cached?.flags[flag.key] };
	}

	function expose(name: string, variant: string, id: string): void {
		const key = `${name}\u0000${id}\u0000${variant}`;
		const now = Date.now();
		if ((exposures.get(key) ?? 0) >= now - EXPOSURE_TTL_MS) return;
		if (exposures.size > MAX_EXPOSURES) exposures.clear();
		exposures.set(key, now);
		onExposure(name, variant, id);
	}

	return {
		decide(name, user) {
			void refresh();
			const flag = rules.get(name);
			if (!flag) return undefined;
			const context = contextOf(user);
			const cohort = citesCohort(flag) ? cohortAnswer(flag, context) : undefined;
			const decision = cohort?.decision ?? evaluate(sha256, flag, context);
			// while Fita hasn't said the user's cohorts, the answer may be about to change, and doesn't count
			if (user && (cohort?.known ?? true)) expose(name, decision.variant, user.id);
			return { ...decision, kind: flag.kind };
		},
		async ready(timeoutMs) {
			if (loaded) {
				void refresh();
				return true;
			}
			if (c.dryRun) return false;
			let timer: ReturnType<typeof setTimeout> | undefined;
			const late = new Promise<void>((resolve) => (timer = setTimeout(resolve, waitMs(timeoutMs))));
			await Promise.race([refresh(), late]);
			clearTimeout(timer);
			return loaded;
		}
	};
}
