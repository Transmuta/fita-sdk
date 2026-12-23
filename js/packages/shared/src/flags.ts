/**
 * Evaluates a flag for a user, exactly as Fita does. The cases in `contract/flags.json` are computed by the API,
 * and every SDK that decides on the server has to reach the same answer. When you change any line here, run the
 * contract.
 *
 * Bucketing is fixed: the user's bucket is the first 4 bytes of the SHA-256 of `"<flag>:<id>"`, modulo 10 thousand,
 * and the split's is that of `"<flag>:split:<id>"`. The SHA-256 comes from outside (`Sha256`), because Node has a
 * synchronous one and the browser doesn't.
 */

export type Sha256 = (text: string) => Uint8Array;

export type FlagVariant = { key: string; value?: string | null };

/** A flag as `GET /v1/flags/rules` returns it: the configuration of a single environment. */
export type FlagRules = {
	key: string;
	kind?: string;
	variants: FlagVariant[];
	fallback: string;
	on: boolean;
	rules: unknown[];
	rest?: string | null;
};

/** Who the user is: the keys as they appear in the API's JSON. */
export type FlagContext = {
	id?: unknown;
	email?: unknown;
	company?: unknown;
	properties?: unknown;
	device?: unknown;
	cohorts?: unknown;
};

export type Decision = { variant: string; value: string };

/**
 * The shape of the rules this SDK was written for (`schema` in GET /v1/flags/rules, `contract/flag_rules.json`). A body
 * without the field comes from a Fita from before it, and is this one.
 */
export const RULES_SCHEMA = 1;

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

/**
 * The flags of a body of GET /v1/flags/rules, or `undefined` when the body is a shape this SDK doesn't know (another
 * `schema`, or not an object): then the rules are not used, because evaluating rules it doesn't understand could give
 * a user the wrong variant. Inside a known body, a flag without the shape of a rule is skipped.
 */
export function readRules(body: unknown): FlagRules[] | undefined {
	if (typeof body !== 'object' || body === null || Array.isArray(body)) return undefined;
	const b = body as Record<string, unknown>;
	if ('schema' in b && b['schema'] !== RULES_SCHEMA) return undefined;
	return Array.isArray(b['flags']) ? b['flags'].filter(isFlagRules) : [];
}

/** The warning when Fita sends rules of a shape this SDK doesn't know. */
export const RULES_SCHEMA_WARNING =
	"flags: Fita sent the rules in a newer shape than this SDK knows (schema). The flags keep the last rules this SDK understood, or the app's fallback; update the SDK.";

const encoder = new TextEncoder();

/** The text of a value, like the API's `text/1`: numbers and booleans become text; anything else, empty. */
export function text(value: unknown): string {
	if (typeof value === 'string') return value;
	if (typeof value === 'number' && Number.isFinite(value)) return String(value);
	if (typeof value === 'boolean') return value ? 'true' : 'false';
	return '';
}

/** The bucket, 0 to 9999, of `id` in the flag `key`. */
export function bucket(sha256: Sha256, key: string, id: string): number {
	const digest = sha256(`${key}:${id}`);
	const n = ((digest[0]! << 24) >>> 0) + (digest[1]! << 16) + (digest[2]! << 8) + digest[3]!;
	return n % 10_000;
}

/** Elixir's `round/1`: halves go away from zero. */
function round(n: number): number {
	return Math.sign(n) * Math.round(Math.abs(n));
}

/** Erlang's ordering of text: byte by byte in UTF-8 (and not JS's UTF-16 ordering). */
function compareBytes(a: string, b: string): number {
	const x = encoder.encode(a);
	const y = encoder.encode(b);
	const n = Math.min(x.length, y.length);
	for (let i = 0; i < n; i++) if (x[i] !== y[i]) return x[i]! - y[i]!;
	return x.length - y.length;
}

function isRecord(value: unknown): value is Record<string, unknown> {
	return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function inside(sha256: Sha256, key: string, id: string, percent: unknown): boolean {
	// from 100 up, everyone (with or without an id), as Fita decides
	if (typeof percent === 'number' && percent >= 100) return true;
	if (id === '') return false;
	if (typeof percent !== 'number' || !Number.isFinite(percent)) return false;
	return bucket(sha256, key, id) < round(percent * 100);
}

function split(sha256: Sha256, key: string, id: string, shares: unknown): string | null {
	const point = id === '' ? 0 : bucket(sha256, `${key}:split`, id);
	const entries = Object.entries(isRecord(shares) ? shares : {})
		.filter((entry): entry is [string, number] => typeof entry[1] === 'number' && entry[1] > 0)
		.sort((a, b) => compareBytes(a[0], b[0]));

	let upto = 0;
	for (const [variant, pct] of entries) {
		upto += round(pct * 100);
		if (point < upto) return variant;
	}
	return null;
}

function matches(who: unknown, context: FlagContext): boolean {
	if (!isRecord(who)) return false;
	switch (who['kind']) {
		case 'everyone':
			return true;
		case 'people': {
			if (!('value' in who)) return false;
			const wanted = text(who['value'])
				.split(',')
				.map((item) => item.trim())
				.filter((item) => item !== '');
			const email = text(context.email);
			return wanted.includes(text(context.id)) || (email !== '' && wanted.includes(email));
		}
		case 'company': {
			if (!('value' in who)) return false;
			const company = text(who['value']);
			return company !== '' && text(context.company) === company;
		}
		case 'property': {
			if (!('prop' in who && 'op' in who && 'value' in who)) return false;
			const properties = context.properties;
			const actual = isRecord(properties) ? text(properties[text(who['prop'])]) : '';
			return who['op'] === '!=' ? actual !== text(who['value']) : actual === text(who['value']);
		}
		case 'device':
			return 'value' in who && text(context.device) === text(who['value']);
		case 'cohort': {
			if (!('value' in who)) return false;
			const cohorts = context.cohorts;
			const list = Array.isArray(cohorts) ? cohorts : cohorts == null ? [] : [cohorts];
			return list.includes(text(who['value']));
		}
		default:
			return false;
	}
}

function decide(sha256: Sha256, flag: FlagRules, context: FlagContext): string | null {
	const id = text(context.id);
	for (const rule of Array.isArray(flag.rules) ? flag.rules : []) {
		if (!isRecord(rule)) continue;
		if (matches(rule['who'] ?? {}, context) && inside(sha256, flag.key, id, rule['percent'])) {
			const variant = split(sha256, flag.key, id, rule['split'] ?? {});
			if (variant != null) return variant;
		}
	}
	return null;
}

/** The variant and the value the user gets. */
export function evaluate(sha256: Sha256, flag: FlagRules, context: FlagContext): Decision {
	let variant =
		flag.on === true
			? (decide(sha256, flag, context) ?? flag.rest ?? flag.fallback)
			: flag.fallback;
	const variants = Array.isArray(flag.variants) ? flag.variants : [];
	if (!variants.some((v) => v.key === variant)) variant = flag.fallback;
	const found = variants.find((v) => v.key === variant && v.value != null);
	return { variant, value: found?.value ?? '' };
}

/** Do this flag's rules ask for the cohort (which only the API knows)? */
export function citesCohort(flag: FlagRules): boolean {
	return (
		flag.on === true &&
		Array.isArray(flag.rules) &&
		flag.rules.some(
			(rule) => isRecord(rule) && isRecord(rule['who']) && rule['who']['kind'] === 'cohort'
		)
	);
}
