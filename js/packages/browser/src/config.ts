/**
 * The `init` options, read and checked: an invalid value becomes the default with a warning, and without a
 * safe public key and host there is no configuration at all (the SDK does not start).
 */

import { readAnswers, type FlagAnswer } from '../../shared/src/answers.ts';
import { burstLimits, type BurstLimits } from '../../shared/src/burst.ts';
import { ignoreMatchers, type Matcher } from '../../shared/src/ignore.ts';
import type { Guard } from '../../shared/src/guard.ts';
import { parseKey, regionHost, safeHost } from '../../shared/src/keys.ts';
import {
	batchOptions,
	checkRegion,
	fraction,
	LEVELS,
	readLevel,
	type Batch
} from '../../shared/src/options.ts';
import { keepNames } from '../../shared/src/person.ts';
import { makePolicy, type Policy } from '../../shared/src/redact.ts';
import { attempt } from '../../shared/src/safe.ts';
import type { Options } from './types.ts';

export type Config = {
	/** The public key. */
	key: string;
	host: string;
	env: string;
	service: string;
	release: string | undefined;
	policy: Policy;
	beforeSend: Options['beforeSend'];
	/** Where the `traceparent` goes, besides the site itself. */
	targets: (string | RegExp)[];
	/** The weight (`LEVELS`) of the minimum log level. */
	minLevel: number;
	/** In `development`: writes to the console, and nothing is sent. */
	dryRun: boolean;
	/** The fraction of visits that go into Analytics. */
	sessionRate: number;
	/** Keeps the last steps, for the error. */
	crumbs: boolean;
	batch: Batch;
	/** The burst cap on logs (contract/burst.json). */
	burst: BurstLimits;
	/** The errors never sent (contract/ignore_errors.json). */
	ignoreErrors: Matcher[];
	/** The user's properties Fita keeps; the others only decide flags. */
	keepProperties: string[];
	/** The flags the server decided, until Fita answers (`bootstrap`). */
	bootstrap: Map<string, FlagAnswer>;
};

// the browser's keepalive carries at most 64 KB per request: the batch does not go over that
const BATCH: Batch = { intervalMs: 1000, maxItems: 100, maxBytes: 60 * 1024 };

/** The configuration, or `undefined` when the SDK cannot start (the warning is already out). */
export function readConfig(o: Options, guard: Guard): Config | undefined {
	const { warn } = guard;
	const key = parseKey(o.key);
	if ('error' in key) {
		warn(
			'init:key',
			`${key.error}: the SDK does not start. Use the project's public key (fita_br_pub_…).`
		);
		return undefined;
	}
	if (key.kind === 'secret') {
		guard.alarm(
			"the SECRET key is in the site's code, visible to anyone who opens the page: the SDK does not start. Replace it with the public key and rotate the secret one in the project's settings."
		);
		return undefined;
	}
	checkRegion(o.region, key.region, (m) => warn('init:region', m));
	const host = o.host ? safeHost(o.host) : regionHost(key.region);
	if (!host) {
		warn('init:host', 'the host must be HTTPS (HTTP only for localhost). The SDK does not start.');
		return undefined;
	}
	const env = o.env ?? 'production';
	const level = readLevel(o.logLevel, env, (m) => warn('init:logLevel', m));
	const sessionRate = fraction(o.sessionSampleRate);
	if (o.sessionSampleRate !== undefined && sessionRate === undefined)
		warn('init:sessionSampleRate', 'sessionSampleRate must be a number from 0 to 1: using 1.');
	return {
		key: key.value,
		host,
		env,
		service: o.service ?? 'browser',
		release: o.release,
		policy: makePolicy(o.redact),
		beforeSend: typeof o.beforeSend === 'function' ? o.beforeSend : undefined,
		targets: Array.isArray(o.tracePropagationTargets) ? o.tracePropagationTargets : [],
		minLevel: LEVELS[level],
		dryRun: env === 'development',
		sessionRate: sessionRate ?? 1,
		crumbs: o.breadcrumbs !== false,
		keepProperties: keepNames(o.keepProperties, (m) => warn('init:keepProperties', m)),
		burst: burstLimits(o.burst, (m) => warn('init:burst', m)),
		ignoreErrors: ignoreMatchers(o.ignoreErrors, (m) => warn('init:ignoreErrors', m)),
		batch: batchOptions(o.batch, BATCH, (m) => warn('init:batch', m)),
		bootstrap: readAnswers(attempt(() => o.bootstrap?.flags, undefined))
	};
}
