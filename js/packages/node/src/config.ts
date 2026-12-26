/**
 * The `init` options, read and checked: the environment wins over the code, a value that won't do becomes the default
 * with a warning, and without a safe key and host there is no configuration at all (the SDK doesn't turn on).
 */

import { parseKey, regionHost, safeHost, type Key } from '../../shared/src/keys.ts';
import {
	batchOptions,
	checkRegion,
	fraction,
	LEVELS,
	readLevel,
	type Batch
} from '../../shared/src/options.ts';
import { keepNames } from '../../shared/src/person.ts';
import { burstLimits, type BurstLimits } from '../../shared/src/burst.ts';
import { ignoreMatchers, type Matcher } from '../../shared/src/ignore.ts';
import { makePolicy, type Policy } from '../../shared/src/redact.ts';
import { readTargets, type Target } from '../../shared/src/targets.ts';
import { ignoredPaths, readPathList, readStaticSwitch } from '../../shared/src/routine.ts';
import { discoverRelease, discoverService, env } from './discover.ts';
import type { Guard } from './guard.ts';
import { metricsMode, type MetricsMode } from './metrics.ts';
import type { Options } from './types.ts';

export type Config = {
	key: Key;
	host: string;
	service: string;
	env: string;
	release: string | undefined;
	/** The weight (`LEVELS`) of the minimum log level. */
	minLevel: number;
	/** In `development`: writes to the console, and nothing goes out. */
	dryRun: boolean;
	beforeSend: Options['beforeSend'];
	policy: Policy;
	sampleRate: number | undefined;
	batch: Batch;
	bufferBytes: number;
	metrics: MetricsMode;
	flagsIntervalMs: number;
	console: boolean;
	captureUncaught: boolean;
	flushOnExit: boolean;
	/** The paths whose requests become neither a trace nor a request metric (contract/routine.json). */
	ignorePaths: string[];
	/** A GET to a static file becomes neither a trace nor a request metric (contract/static-assets.json). */
	ignoreStaticAssets: boolean;
	/** The burst cap on logs (contract/burst.json). */
	burst: BurstLimits;
	/** The errors never sent (contract/ignore_errors.json). */
	ignoreErrors: Matcher[];
	/** The request's last steps go with its error (contract/breadcrumbs.json). */
	breadcrumbs: boolean;
	/** The steps keep the whole path of a URL, with what can be a secret in it. */
	breadcrumbPaths: 'masked' | 'full';
	/** Where the `traceparent` goes in outgoing calls; nowhere by default. */
	propagationTargets: Target[];
	/** The user's properties Fita keeps; the others only decide flags. */
	keepProperties: string[];
};

const BATCH: Batch = { intervalMs: 1000, maxItems: 500, maxBytes: 1024 * 1024 };
const BUFFER_BYTES = 10 * 1024 * 1024;
const FLAGS_INTERVAL_MS = 30_000;
const MIN_FLAGS_INTERVAL_MS = 1000;
const MAX_FLAGS_INTERVAL_MS = 60 * 60_000;

function readKey(o: Options, warn: Guard['warn']): Key | undefined {
	const key = parseKey(env('FITA_KEY') ?? o.key);
	if ('error' in key) {
		warn('init:key', `${key.error}: the SDK stays off. Set FITA_KEY to the project's secret key.`);
		return undefined;
	}
	if (key.kind === 'public')
		warn(
			'init:public',
			'on the server, use the secret key (fita_…_sec_…): the public key can only send events and read flags, so logs and errors will be rejected.'
		);
	return key;
}

function readHost(o: Options, key: Key, warn: Guard['warn']): string | undefined {
	const raw = env('FITA_HOST') ?? o.host;
	const host = raw ? safeHost(raw) : regionHost(key.region);
	if (host) return host;
	warn(
		'init:host',
		'the host must use HTTPS (HTTP only for localhost): the key cannot cross the network unencrypted. The SDK stays off.'
	);
	return undefined;
}

function readSampleRate(o: Options, warn: Guard['warn']): number | undefined {
	const raw = env('FITA_SAMPLE_RATE') ?? o.sampleRate;
	const rate = fraction(raw);
	if (raw !== undefined && rate === undefined)
		warn('init:sampleRate', 'sampleRate must be a number from 0 to 1: using the default.');
	return rate;
}

/** From 1 s to 1 h: a timer with 0, `NaN` or `Infinity` fires without stopping, and each one is a request to Fita. */
function readFlagsInterval(o: Options, warn: Guard['warn']): number {
	const raw: unknown = o.flagsIntervalMs;
	if (raw === undefined || raw === null) return FLAGS_INTERVAL_MS;
	if (typeof raw !== 'number' || Number.isNaN(raw)) {
		warn('init:flagsIntervalMs', 'flagsIntervalMs must be a number: using the default, 30000.');
		return FLAGS_INTERVAL_MS;
	}
	const value = Math.min(MAX_FLAGS_INTERVAL_MS, Math.max(MIN_FLAGS_INTERVAL_MS, raw));
	if (value !== raw)
		warn(
			'init:flagsIntervalMs',
			`flagsIntervalMs goes from ${MIN_FLAGS_INTERVAL_MS} to ${MAX_FLAGS_INTERVAL_MS}: using ${value}.`
		);
	return value;
}

function readPolicy(o: Options, warn: Guard['warn']): Policy {
	const policy = makePolicy(o.redact);
	if (policy.released.length > 0)
		warn(
			'init:allow',
			`redact.allow lets ${policy.released.join(', ')} through: the value goes to Fita in the clear.`
		);
	return policy;
}

const YES = new Set(['true', '1', 'on', 'yes']);
const NO = new Set(['false', '0', 'off', 'no']);

/** `FITA_TRACE_ROUTINE` (true or false) wins over `traceRoutine`. */
function keepsRoutine(o: Options): boolean {
	const raw = env('FITA_TRACE_ROUTINE')?.toLowerCase();
	if (raw !== undefined && YES.has(raw)) return true;
	if (raw !== undefined && NO.has(raw)) return false;
	return o.traceRoutine === true;
}

/** The default list, plus the app's (`ignorePaths` and `FITA_IGNORE_PATHS`); none when it keeps the routine. */
const readIgnorePaths = (o: Options): string[] =>
	ignoredPaths(
		[
			...(Array.isArray(o.ignorePaths) ? o.ignorePaths : []),
			...readPathList(env('FITA_IGNORE_PATHS'))
		],
		keepsRoutine(o)
	);

/** The configuration, or `undefined` when the SDK can't turn on (the warning is already out). */
export function readConfig(o: Options, warn: Guard['warn']): Config | undefined {
	const key = readKey(o, warn);
	if (!key) return undefined;
	checkRegion(env('FITA_REGION') ?? o.region, key.region, (m) => warn('init:region', m));
	const host = readHost(o, key, warn);
	if (!host) return undefined;
	const environment = env('FITA_ENV') ?? o.env ?? 'production';
	return {
		key,
		host,
		env: environment,
		dryRun: environment === 'development',
		minLevel:
			LEVELS[
				readLevel(env('FITA_LOG_LEVEL') ?? o.logLevel, environment, (m) => warn('init:logLevel', m))
			],
		sampleRate: readSampleRate(o, warn),
		batch: batchOptions(o.batch, BATCH, (m) => warn(`init:batch:${m}`, m)),
		policy: readPolicy(o, warn),
		service: env('FITA_SERVICE') ?? o.service ?? discoverService(),
		release: env('FITA_RELEASE') ?? o.release ?? discoverRelease(),
		beforeSend: typeof o.beforeSend === 'function' ? o.beforeSend : undefined,
		bufferBytes:
			typeof o.bufferBytes === 'number' && o.bufferBytes > 0 ? o.bufferBytes : BUFFER_BYTES,
		metrics: metricsMode(o.metrics, env('FITA_METRICS'), key.kind === 'public', (m) =>
			warn('init:metrics', m)
		),
		flagsIntervalMs: readFlagsInterval(o, warn),
		console: o.console !== false,
		captureUncaught: o.captureUncaught !== false,
		flushOnExit: o.flushOnExit !== false,
		ignorePaths: readIgnorePaths(o),
		ignoreStaticAssets:
			readStaticSwitch(env('FITA_IGNORE_STATIC_ASSETS')) ?? o.ignoreStaticAssets !== false,
		burst: burstLimits(o.burst, (m) => warn(`init:burst:${m}`, m)),
		ignoreErrors: ignoreMatchers(o.ignoreErrors, (m) => warn(`init:ignoreErrors:${m}`, m)),
		keepProperties: keepNames(o.keepProperties, (m) => warn('init:keepProperties', m)),
		propagationTargets: readTargets(
			env('FITA_TRACE_PROPAGATION_TARGETS') ?? o.tracePropagationTargets,
			(m) => warn('init:tracePropagationTargets', m)
		),
		breadcrumbs: o.breadcrumbs !== false,
		breadcrumbPaths:
			typeof o.breadcrumbs === 'object' && o.breadcrumbs?.fullPaths === true ? 'full' : 'masked'
	};
}
