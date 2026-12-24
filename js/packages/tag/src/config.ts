/**
 * The options of `/v1.js`, read from the tag's attributes:
 *
 *   <script src="https://fita.sh/v1.js" data-key="fita_br_pub_…" defer></script>
 *
 * The names are those of `fita.init` and `replay({...})`, as attributes:
 *
 * | attribute | what it does | without it |
 * |---|---|---|
 * | `data-key` | the project's **public** key (the secret one is refused) | the script stays off |
 * | `data-host` | another ingest host (a proxy on the site's domain) | the one for the key's region |
 * | `data-env` | the environment | `production` |
 * | `data-release` | the site's release | none |
 * | `data-consent` | `pending` holds everything until `fita.consent(true)` | `granted` |
 * | `data-console` | `all` sends the whole console, `off` sends nothing | warnings and errors |
 * | `data-replay` | `off` turns session replay off | on |
 * | `data-replay-sample-rate` | the fraction of visits recorded, while nobody has chosen in Fita | 0.1 |
 * | `data-replay-on-error` | the fraction of the others that start recording at the first error, likewise | 1 |
 * | `data-mask-text` | `false` shows the page's text (form fields never leave) | hidden |
 * | `data-block-media` | `false` shows images and video | hidden |
 * | `data-replay-pages` | the only pages recorded, by path, with `*`, separated by commas | all of them |
 * | `data-replay-ignore-pages` | the pages never recorded, likewise; they add up with the ones chosen in Fita | none |
 * | `data-region` | the region (`br`, `us`, `de`); the key's is the one used | the key's |
 * | `data-service` | the site's name in logs and errors | `browser` |
 * | `data-log-level` | the minimum log level (`debug`, `info`, `warn`, `error`) | `info` in production |
 * | `data-session-sample-rate` | the fraction of visits that go to Analytics | 1 |
 * | `data-vitals` | `off` doesn't measure Web Vitals | measured |
 * | `data-traces` | `off` turns browser traces off on this site | the fraction chosen in Fita |
 * | `data-breadcrumbs` | `off` sends errors without the last steps | with the steps |
 * | `data-keep-properties` | the properties of `identify` that Fita keeps, by name, separated by commas | none; they only decide flags |
 * | `data-batch-interval-ms`, `data-batch-max-items`, `data-batch-max-bytes` | the batch | 1000, 100, 61440 |
 */

import type { Consent, Options } from '../../browser/src/index.ts';
import type { ReplayOptions } from '../../browser-replay/src/index.ts';
import { fraction } from '../../shared/src/options.ts';

export type TagConfig = {
	options: Omit<Options, 'replay'>;
	replay: ReplayOptions | null;
};

type Attributes = { getAttribute(name: string): string | null };

const DEFAULT_SAMPLE_RATE = 0.1;
const DEFAULT_ON_ERROR = 1;

const off = (value: string | undefined) => value === 'off' || value === 'false';

function number(value: string | undefined): number | undefined {
	if (value === undefined) return undefined;
	const n = Number(value);
	return Number.isFinite(n) ? n : undefined;
}

/** A list of paths in an attribute: separated by commas or spaces. */
const paths = (value: string | undefined): string[] | undefined =>
	value === undefined ? undefined : value.split(/[\s,]+/).filter(Boolean);

function consoleMode(value: string | null): Options['console'] {
	if (value === 'all') return 'all';
	if (value === 'off' || value === 'false') return false;
	return 'warn';
}

/** The tag's options, or `null` without a public key (a secret one in the page would leak: the tag refuses it). */
export function readTag(script: Attributes | null): TagConfig | null {
	const read = (name: string) => script?.getAttribute(name)?.trim() || undefined;
	const key = read('data-key') ?? '';
	if (!key || /_sec_/.test(key)) return null;
	const consent: Consent = read('data-consent') === 'pending' ? 'pending' : 'granted';
	const options: TagConfig['options'] = {
		key,
		host: read('data-host')?.replace(/\/+$/, ''),
		env: read('data-env'),
		release: read('data-release'),
		consent,
		console: consoleMode(read('data-console') ?? null)
	};
	// the newer options only go in when the attribute is in the tag: without it, the SDK's default applies
	const region = read('data-region');
	if (region) options.region = region as Options['region'];
	const service = read('data-service');
	if (service) options.service = service;
	const level = read('data-log-level');
	if (level) options.logLevel = level as Options['logLevel'];
	const rate = read('data-session-sample-rate');
	if (rate !== undefined) options.sessionSampleRate = fraction(rate) ?? 1;
	if (off(read('data-vitals'))) options.vitals = false;
	if (off(read('data-traces'))) options.traces = false;
	if (off(read('data-breadcrumbs'))) options.breadcrumbs = false;
	const keep = paths(read('data-keep-properties'));
	if (keep) options.keepProperties = keep;
	const batch = {
		intervalMs: number(read('data-batch-interval-ms')),
		maxItems: number(read('data-batch-max-items')),
		maxBytes: number(read('data-batch-max-bytes'))
	};
	if (Object.values(batch).some((v) => v !== undefined))
		options.batch = Object.fromEntries(Object.entries(batch).filter(([, v]) => v !== undefined));
	return {
		options,
		replay:
			read('data-replay') === 'off'
				? null
				: {
						sampleRate: fraction(read('data-replay-sample-rate')) ?? DEFAULT_SAMPLE_RATE,
						onError: fraction(read('data-replay-on-error')) ?? DEFAULT_ON_ERROR,
						maskAllText: read('data-mask-text') !== 'false',
						blockAllMedia: read('data-block-media') !== 'false',
						pages: paths(read('data-replay-pages')),
						ignorePages: paths(read('data-replay-ignore-pages'))
					}
	};
}
