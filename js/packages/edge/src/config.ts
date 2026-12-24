/**
 * The options of `init`, read and checked like Node's: a value that won't do becomes the default with a warning, and
 * without a safe key and host there is no configuration at all (the SDK doesn't turn on). On the edge there is no
 * process environment: the options come from the code (`withFita((env) => ({ key: env.FITA_KEY }))`), and
 * `process.env` is read only where the runtime has it (Vercel Edge).
 */

import { burstLimits, type BurstLimits } from '../../shared/src/burst.ts';
import { parseKey, regionHost, safeHost, type Key } from '../../shared/src/keys.ts';
import {
	batchOptions,
	checkRegion,
	LEVELS,
	readLevel,
	type Batch,
	type BatchOptions,
	type Level,
	type Region
} from '../../shared/src/options.ts';
import { keepNames } from '../../shared/src/person.ts';
import {
	makePolicy,
	type Policy,
	type RedactOptions,
	type RedactRule
} from '../../shared/src/redact.ts';

/** What `beforeSend` receives: a log, an error (the Sentry event) or an Analytics event. */
export type SendItem = { type: 'log' | 'error' | 'event'; data: Record<string, unknown> };

export type EdgeOptions = {
	/** The project's secret key (`fita_br_sec_…`), from the runtime's secrets (`env.FITA_KEY`). */
	key?: string | undefined;
	/** The service name: `edge` by default. */
	service?: string | undefined;
	/** The environment: `production` by default. In `development`, writes to the console and doesn't send. */
	env?: string | undefined;
	/** The deploy's version (the commit), so Fita can tell which deploy an error started in. */
	release?: string | undefined;
	/** Another ingest host (HTTPS only, except `localhost`). */
	host?: string | undefined;
	/** The region (`br`, `us`, `de`): the key already says its own, and the key's is the one used. */
	region?: Region | undefined;
	/** The minimum log level: `info` in production, `debug` elsewhere. */
	logLevel?: Level | undefined;
	/** The batch: `{ intervalMs: 1000, maxItems: 500, maxBytes: 1048576 }`, whichever comes first. */
	batch?: BatchOptions | undefined;
	/** At most `max` logs per `periodMs` (10,000 per 5 s by default); `false` turns it off. */
	burst?: { max?: number; periodMs?: number } | false | undefined;
	/** What to hide besides what is hidden by default (password, token, `authorization`, cookie…), or what to let through. */
	redact?: RedactRule[] | RedactOptions | undefined;
	/** Receives each item and returns it changed, or `null` not to send it. */
	beforeSend?: ((item: SendItem) => SendItem | null) | undefined;
	/**
	 * The user's properties (`identify(id, { properties })`) that Fita keeps, shown on the person's page and usable in
	 * cohorts: a list of names (`['plan', 'country']`). The others only decide flags. None by default.
	 */
	keepProperties?: string[] | undefined;
	/** How often to fetch the flag rules again, in ms: 30 s by default. */
	flagsIntervalMs?: number | undefined;
	/** `false` turns everything off (for tests) without removing the calls from the code. */
	enabled?: boolean | undefined;
};

export type Config = {
	key: Key;
	host: string;
	service: string;
	env: string;
	release: string | undefined;
	minLevel: number;
	dryRun: boolean;
	beforeSend: EdgeOptions['beforeSend'];
	policy: Policy;
	batch: Batch;
	burst: BurstLimits;
	flagsIntervalMs: number;
	/** The user's properties Fita keeps; the others only decide flags. */
	keepProperties: string[];
};

const BATCH: Batch = { intervalMs: 1000, maxItems: 500, maxBytes: 1024 * 1024 };

/** The runtime's environment variable, where there is one (Vercel Edge, Deno with permission); never throws. */
export function envVar(name: string): string | undefined {
	try {
		const value = (globalThis as { process?: { env?: Record<string, string | undefined> } }).process
			?.env?.[name];
		return value === undefined || value === '' ? undefined : value;
	} catch {
		return undefined;
	}
}

/** The configuration, or `undefined` when the SDK can't turn on (the warning is already out). */
export function readConfig(
	o: EdgeOptions,
	warn: (topic: string, message: string) => void
): Config | undefined {
	const key = parseKey(o.key ?? envVar('FITA_KEY'));
	if ('error' in key) {
		warn('init:key', `${key.error}: the SDK stays off. Pass the project's secret key as \`key\`.`);
		return undefined;
	}
	if (key.kind === 'public')
		warn(
			'init:public',
			'on the edge, use the secret key (fita_…_sec_…): the public key can only send events and read flags, so logs and errors will be rejected.'
		);
	checkRegion(o.region, key.region, (m) => warn('init:region', m));
	const rawHost = o.host ?? envVar('FITA_HOST');
	const host = rawHost ? safeHost(rawHost) : regionHost(key.region);
	if (!host) {
		warn(
			'init:host',
			'the host must use HTTPS (HTTP only for localhost): the key cannot cross the network unencrypted. The SDK stays off.'
		);
		return undefined;
	}
	const environment = o.env ?? envVar('FITA_ENV') ?? 'production';
	const policy = makePolicy(o.redact);
	if (policy.released.length > 0)
		warn(
			'init:allow',
			`redact.allow lets ${policy.released.join(', ')} through: the value goes to Fita in the clear.`
		);
	const release = o.release ?? envVar('FITA_RELEASE');
	return {
		key,
		host,
		service: o.service ?? envVar('FITA_SERVICE') ?? 'edge',
		env: environment,
		release,
		minLevel: LEVELS[readLevel(o.logLevel, environment, (m) => warn('init:logLevel', m))],
		dryRun: environment === 'development',
		beforeSend: typeof o.beforeSend === 'function' ? o.beforeSend : undefined,
		policy,
		batch: batchOptions(o.batch, BATCH, (m) => warn('init:batch', m)),
		keepProperties: keepNames(o.keepProperties, (m) => warn('init:keepProperties', m)),
		burst: burstLimits(o.burst, (m) => warn('init:burst', m)),
		flagsIntervalMs:
			typeof o.flagsIntervalMs === 'number' && o.flagsIntervalMs > 0 ? o.flagsIntervalMs : 30_000
	};
}
