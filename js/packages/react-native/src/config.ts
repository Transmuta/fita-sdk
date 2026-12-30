/**
 * The `init` options, read and checked: an invalid value becomes the default with a warning, and without a
 * safe public key and host there is no configuration at all (the SDK does not start).
 */

import { burstLimits, type BurstLimits } from '../../shared/src/burst.ts';
import { ignoreMatchers, type Matcher } from '../../shared/src/ignore.ts';
import type { Guard } from '../../shared/src/guard.ts';
import { parseKey, regionHost, type Key } from '../../shared/src/keys.ts';
import {
	batchOptions,
	checkRegion,
	LEVELS,
	readLevel,
	type Batch
} from '../../shared/src/options.ts';
import { keepNames } from '../../shared/src/person.ts';
import { makePolicy, type Policy } from '../../shared/src/redact.ts';
import type { DeviceInfo } from './native.ts';
import type { Options } from './types.ts';
import { safeHost } from './urls.ts';

export type Config = {
	/** The public key. */
	key: string;
	host: string;
	env: string;
	service: string;
	release: string | undefined;
	policy: Policy;
	beforeSend: Options['beforeSend'];
	/** Where the `traceparent` goes. */
	targets: (string | RegExp)[];
	/** Device traces may be on: `false` in the code, or `development`, turns them off whatever Fita says. */
	traces: boolean;
	/** The weight (`LEVELS`) of the minimum log level. */
	minLevel: number;
	/** In `development`: writes to the console, and nothing is sent. */
	dryRun: boolean;
	batch: Batch;
	/** The burst cap on logs (contract/burst.json). */
	burst: BurstLimits;
	/** The errors never sent (contract/ignore_errors.json). */
	ignoreErrors: Matcher[];
	/** The user's properties Fita keeps; the others only decide flags. */
	keepProperties: string[];
};

const BATCH: Batch = { intervalMs: 1000, maxItems: 100, maxBytes: 60 * 1024 };

/** The public key, or `undefined` (the warning is already out). */
export function readKey(o: Options, guard: Guard): Key | undefined {
	const key = parseKey(o.key);
	if ('error' in key) {
		guard.warn(
			'init:key',
			`${key.error}: the SDK does not start. Use the project's public key (fita_br_pub_…).`
		);
		return undefined;
	}
	if (key.kind === 'secret') {
		guard.alarm(
			"the SECRET key is in the app's code, visible to anyone who opens the package: the SDK does not start. Replace it with the public key (fita_br_pub_…) and rotate the secret one in the project's settings."
		);
		return undefined;
	}
	return key;
}

/** The ingest host, or `undefined` (the warning is already out). */
export function readHost(o: Options, key: Key, guard: Guard): string | undefined {
	checkRegion(o.region, key.region, (m) => guard.warn('init:region', m));
	const host = o.host ? safeHost(o.host) : regionHost(key.region);
	if (host) return host;
	guard.warn(
		'init:host',
		'the host must be HTTPS (HTTP only for this machine): the key cannot cross the network without encryption. The SDK does not start.'
	);
	return undefined;
}

/** The rest of the configuration. Without the option, the service and the version are the installed app's (`device`). */
export function readConfig(
	o: Options,
	key: Key,
	host: string,
	device: DeviceInfo,
	{ warn }: Guard
): Config {
	const env = o.env || 'production';
	const level = readLevel(o.logLevel, env, (m) => warn('init:logLevel', m));
	const policy = makePolicy(o.redact);
	if (policy.released.length > 0)
		warn(
			'init:allow',
			`redact.allow lets ${policy.released.join(', ')} through: the value goes to Fita in the clear.`
		);
	return {
		key: key.value,
		host,
		env,
		service: o.service || device.app || 'react-native',
		release: o.release || device.version || undefined,
		policy,
		beforeSend: typeof o.beforeSend === 'function' ? o.beforeSend : undefined,
		targets: Array.isArray(o.tracePropagationTargets) ? o.tracePropagationTargets : [],
		traces: o.traces !== false && env !== 'development',
		minLevel: LEVELS[level],
		dryRun: env === 'development',
		keepProperties: keepNames(o.keepProperties, (m) => warn('init:keepProperties', m)),
		burst: burstLimits(o.burst, (m) => warn('init:burst', m)),
		ignoreErrors: ignoreMatchers(o.ignoreErrors, (m) => warn('init:ignoreErrors', m)),
		batch: batchOptions(o.batch, BATCH, (m) => warn('init:batch', m))
	};
}
