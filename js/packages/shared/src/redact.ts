/**
 * What never leaves the app (https://fita.sh/docs/sdk, "What never leaves the app"): every log, error and event
 * goes through here before entering the queue. Two layers:
 *
 *   - **always hidden**, with no option to turn it off: password, secret, token, API key, private key,
 *     credential, `authorization`, cookie and CSRF, by field name; and, in every text, `Bearer …`, a JWT, the
 *     value of an address parameter with a secret name (`?token=…`) and that of a field of an object that was
 *     turned into text (`redact-objects.ts`). No comparable SDK sends these by default, and a leak here is a
 *     customer's credential in the hands of whoever reads the log;
 *   - **hidden by default, the app chooses**: CPF, CNPJ, card and CVV, by field name and by format in every text
 *     (a card that passes Luhn, a CPF and a CNPJ with the right check digits). `allow` lets an exact name
 *     through (`discard`, which contains "card"), and `patterns: false` turns off the search by format.
 *
 * The field name goes through the same text search. It is compared without case and without `-` and `_`
 * (`accessToken`, `X-Api-Key`, `user_password`). And the size is capped: text up to 32 KB, 10 levels, 200 fields
 * per object (in a log, not counting the SDK's own), 100 items per list and 50 thousand objects in all.
 */

import { hideFields, REDACTED } from './redact-objects.ts';
import { attempt, UNREADABLE } from './safe.ts';
import { cut } from './text.ts';

export { REDACTED };

/** The names that never leave: no option removes any of them. */
const ALWAYS = [
	'senha',
	'password',
	'passwd',
	'secret',
	'token',
	'apikey',
	'privatekey',
	'credential',
	'authorization',
	'cookie',
	'csrf',
	'xsrf'
];

/** The names hidden by default, which the app can let through with `allow`. */
const BY_DEFAULT = ['cartao', 'card', 'cvv', 'cpf', 'cnpj'];

const MAX_STRING = 32 * 1024;
const MAX_DEPTH = 10;
const MAX_KEYS = 200;
const MAX_ITEMS = 100;
// Only for a graph where everything points to everything (the nodes of a diagram, the entities of an ORM): within the
// other limits, 12 such objects would already take hundreds of millions of steps, with the app stopped.
const MAX_OBJECTS = 50_000;

export type RedactRule = string | RegExp;

export type RedactOptions = {
	/** Extra fields to hide, by name (contains) or expression. */
	fields?: RedactRule[] | undefined;
	/** Exact names that may go through, among those hidden by default. The ones that never leave don't. */
	allow?: string[] | undefined;
	/** Looks for CPF, CNPJ and card numbers in every text. On by default. */
	patterns?: boolean | undefined;
};

export type Policy = {
	isSecretName: (name: string) => boolean;
	patterns: boolean;
	/** The names in `allow` that were ignored, because they are among the ones that never leave. */
	refused: string[];
};

const normalize = (name: string) => name.toLowerCase().replace(/[^a-z0-9]/g, '');

/** The redaction policy from the `redact` option (a list of fields, or the object). */
export function makePolicy(
	option: readonly RedactRule[] | RedactOptions | undefined = undefined
): Policy {
	const o: RedactOptions = Array.isArray(option)
		? { fields: [...(option as readonly RedactRule[])] }
		: option && typeof option === 'object'
			? (option as RedactOptions)
			: {};
	const extra = Array.isArray(o.fields) ? o.fields : [];
	const added = extra
		.filter((r): r is string => typeof r === 'string')
		.map(normalize)
		.filter((n) => n !== '');
	const expressions = extra.filter((r): r is RegExp => r instanceof RegExp);
	const always = (n: string) => ALWAYS.some((item) => n.includes(item));

	const allowed = new Set<string>();
	const refused: string[] = [];
	for (const name of Array.isArray(o.allow) ? o.allow : []) {
		if (typeof name !== 'string') continue;
		const n = normalize(name);
		if (n === '') continue;
		if (always(n)) refused.push(name);
		else allowed.add(n);
	}

	return {
		isSecretName: (name) => {
			const n = normalize(name);
			if (always(n)) return true;
			if (allowed.has(n)) return false;
			return (
				BY_DEFAULT.some((item) => n.includes(item)) ||
				added.some((item) => n.includes(item)) ||
				expressions.some((p) => safeTest(p, name))
			);
		},
		patterns: o.patterns !== false,
		refused
	};
}

function safeTest(pattern: RegExp, value: string): boolean {
	pattern.lastIndex = 0;
	try {
		return pattern.test(value);
	} catch {
		return false;
	}
}

function luhn(digits: string): boolean {
	let sum = 0;
	for (let i = 0; i < digits.length; i++) {
		let d = digits.charCodeAt(digits.length - 1 - i) - 48;
		if (i % 2 === 1) {
			d *= 2;
			if (d > 9) d -= 9;
		}
		sum += d;
	}
	return sum % 10 === 0;
}

function cpfOk(d: string): boolean {
	if (/^(\d)\1{10}$/.test(d)) return false;
	const check = (len: number) => {
		let sum = 0;
		for (let i = 0; i < len; i++) sum += (d.charCodeAt(i) - 48) * (len + 1 - i);
		const r = (sum * 10) % 11;
		return (r === 10 ? 0 : r) === d.charCodeAt(len) - 48;
	};
	return check(9) && check(10);
}

function cnpjOk(d: string): boolean {
	if (/^(\d)\1{13}$/.test(d)) return false;
	const check = (len: number) => {
		const weights =
			len === 12 ? [5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2] : [6, 5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2];
		let sum = 0;
		for (let i = 0; i < len; i++) sum += (d.charCodeAt(i) - 48) * weights[i]!;
		const r = sum % 11;
		return (r < 2 ? 0 : 11 - r) === d.charCodeAt(len) - 48;
	};
	return check(12) && check(13);
}

// Runs of 11 to 19 digits, with a dot, dash, slash or space between them, that don't touch an ASCII letter or a digit
// on either side: the release's SHA, a UUID and a hexadecimal id are not documents. The cost: a CPF glued to letters
// ("CPF52998224725") isn't found in the text (a field with a sensitive name is still hidden by name). No lookbehind:
// in an old Safari it is a syntax error and would take down the site's bundle.
const DIGIT_RUN = /(^|[^0-9A-Za-z])(\d(?:[ ./-]?\d){10,18})(?![0-9A-Za-z])/g;
// An address parameter: after ?, &, ; or a space, or at the start of the text. The start matters: OpenTelemetry
// records the query without the ? (url.query = "token=…&id=7"), and a log writes "token=abc".
//
// The expression matches only the name and the equals sign, and the secret word is looked up in the name, in
// `hideParams`. With the word inside it (`[a-z0-9_-]*(?:token|key|…)[a-z0-9_-]*=`), an address with "key" repeated
// and no equals sign made the search backtrack at every letter: 33 KB, from a single request, stopped the process for
// seconds.
const PARAM = /(?:^|[?&;\s])([a-z0-9_-]*)=/gi;
const SECRET_WORD = /token|key|senha|secret|password|passwd|code|signature|sig|auth/i;
const PARAM_VALUE = /[^&#\s"']*/y;
// what belongs to an object: the quoted value (`code="…"`), and what `hideFields` has already hidden
const NOT_PARAM = /\\*["']|\[redacted\](?=[,}\])"'\s&#]|$)/y;

// `Bearer <token>`: 8 token characters or more. Something short and made only of letters is a word ("Bearer
// authentication failed"), and stays.
const BEARER = /(^|[^a-z0-9])(bearer[ \t]+)([a-z0-9._~+/=-]{8,})/gi;
const WORD = /^[a-z]{1,19}\.?$/i;
// A JWT on its own. What comes before can't be from its alphabet: without that, "eyJ" repeated would restart the
// search every three letters.
const JWT = /(^|[^A-Za-z0-9_-])eyJ[A-Za-z0-9_-]+\.eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*/g;

/** Is this the name of a secret parameter? */
export const isSecretParam = (name: string): boolean => SECRET_WORD.test(name);

/** The text with the value of every parameter with a secret name hidden. */
function hideParams(text: string): string {
	let out = '';
	let from = 0;
	PARAM.lastIndex = 0;
	for (let m = PARAM.exec(text); m; m = PARAM.exec(text)) {
		NOT_PARAM.lastIndex = PARAM.lastIndex;
		if (!isSecretParam(m[1]!) || NOT_PARAM.test(text)) continue;
		PARAM_VALUE.lastIndex = PARAM.lastIndex;
		PARAM_VALUE.test(text);
		out += text.slice(from, PARAM.lastIndex) + REDACTED;
		from = PARAM_VALUE.lastIndex;
		// the next one's separator isn't part of the value
		PARAM.lastIndex = from;
	}
	return from === 0 ? text : out + text.slice(from);
}

/**
 * The text without credentials (`Bearer`, the JWT, the field with a secret name and the parameter with a secret
 * name), always, and without card, CPF and CNPJ when `patterns` is on. The order matters: a document replaced in the
 * middle of a JWT would break it apart, and in `authorization:Bearer abc` the field and the parameter only go up to
 * the space.
 */
export function redactText(value: string, { isSecretName, patterns }: Policy): string {
	let out = value.length > MAX_STRING ? `${cut(value, MAX_STRING)}…` : value;
	if (/bearer/i.test(out))
		out = out.replace(BEARER, (all, before: string, word: string, token: string) =>
			WORD.test(token) ? all : before + word + REDACTED
		);
	if (out.includes('eyJ')) out = out.replace(JWT, `$1${REDACTED}`);
	if (/[:=]/.test(out)) out = hideFields(out, isSecretName);
	if (patterns && /\d/.test(out)) {
		out = out.replace(DIGIT_RUN, (match, before: string, run: string) => {
			const digits = run.replace(/\D/g, '');
			const secret =
				(digits.length === 11 && cpfOk(digits)) ||
				(digits.length === 14 && cnpjOk(digits)) ||
				// all-equal digits (a zeroed UUID) pass Luhn, and are not a card
				(digits.length >= 13 && digits.length <= 19 && !/^(\d)\1+$/.test(digits) && luhn(digits));
			return secret ? before + REDACTED : match;
		});
	}
	return out.includes('=') ? hideParams(out) : out;
}

/** The first `max` of `items`. Stops at the cap: the list may be sparse with billions of positions, or never end. */
function firstOf<T>(items: Iterable<T>, max: number): T[] {
	const out: T[] = [];
	for (const item of items) {
		if (out.length >= max) break;
		out.push(item);
	}
	return out;
}

/**
 * A copy of the value that can become JSON, already without what must not leave. Never throws: what can't be read (a
 * getter that throws, a cycle, `BigInt`) becomes text or disappears. The `own` fields, at the first level, don't
 * count towards the field cap.
 */
export function redact(value: unknown, policy: Policy, own?: RegExp): unknown {
	const seen = new WeakSet<object>();
	let objects = 0;

	const walk = (v: unknown, depth: number): unknown => {
		if (v == null || typeof v === 'boolean') return v;
		if (typeof v === 'number') return Number.isFinite(v) ? v : String(v);
		if (typeof v === 'string') return redactText(v, policy);
		if (typeof v === 'bigint') return v.toString();
		if (typeof v === 'function' || typeof v === 'symbol') return undefined;
		if (typeof v !== 'object') return undefined;
		if (depth >= MAX_DEPTH || ++objects > MAX_OBJECTS) return '[…]';
		if (seen.has(v)) return '[circular]';
		seen.add(v);
		try {
			if (v instanceof Date) return Number.isNaN(v.getTime()) ? null : v.toISOString();
			if (v instanceof Error) {
				return walk({ name: v.name, message: v.message, stack: v.stack }, depth);
			}
			if (Array.isArray(v) || v instanceof Set) {
				const items = firstOf(v as Iterable<unknown>, MAX_ITEMS);
				return items.map((item) => walk(item, depth + 1) ?? null);
			}
			if (ArrayBuffer.isView(v) || v instanceof ArrayBuffer) return `[${v.byteLength} bytes]`;
			let room = MAX_KEYS;
			const entries: [string, unknown][] =
				v instanceof Map
					? firstOf(v.entries(), MAX_KEYS).map(([k, val]) => [String(k), val])
					: Object.keys(v)
							.filter((k) => (depth === 0 && own?.test(k)) || room-- > 0)
							.map((k) => [k, (v as Record<string, unknown>)[k]]);
			const out: Record<string, unknown> = {};
			for (const [k, val] of entries) {
				const clean = policy.isSecretName(k) ? REDACTED : walk(val, depth + 1);
				// the name is the app's text as much as the value is
				if (clean !== undefined) out[redactText(k, policy)] = clean;
			}
			return out;
		} catch {
			return UNREADABLE;
		} finally {
			seen.delete(v);
		}
	};

	return walk(value, 0);
}

/**
 * The text of a value the app threw in place of an error, sent as a message or wrote to the console. An object
 * becomes JSON, and in text redaction wouldn't find the field by name (`{"senha":"…"}`): that is why it is redacted
 * first.
 */
export function textOf(value: unknown, policy?: Policy): string {
	if (typeof value === 'string') return value;
	const json =
		typeof value === 'object'
			? attempt(() => JSON.stringify(value) as string | undefined, undefined)
			: undefined;
	if (json === undefined) return attempt(() => String(value), UNREADABLE);
	return policy ? JSON.stringify(redact(JSON.parse(json), policy)) : json;
}

// The ids the SDK itself sets (the trace's and the error event's) go through intact, if they have the exact shape of
// an id: 32 or 16 lowercase hexadecimal characters. In any other shape (whatever the app or beforeSend puts there),
// redaction applies as always.
const TRACE_ID = /^[0-9a-f]{32}$/;
const SPAN_ID = /^[0-9a-f]{16}$/;
const IDS: Record<string, [string[], RegExp][]> = {
	log: [
		[['trace_id'], TRACE_ID],
		[['span_id'], SPAN_ID]
	],
	error: [
		[['event_id'], TRACE_ID],
		[['contexts', 'trace', 'trace_id'], TRACE_ID],
		[['contexts', 'trace', 'span_id'], SPAN_ID]
	]
};

function dig(value: unknown, path: string[]): unknown {
	let node = value;
	for (const key of path) {
		if (!node || typeof node !== 'object' || Array.isArray(node)) return undefined;
		node = (node as Record<string, unknown>)[key];
	}
	return node;
}

// The fields the SDK itself sets in a log (`url`, in the browser, and `screen`, on the phone). The cap is for the
// app's fields: counted together, a log with 200 fields lost its own message.
const OWN =
	/^(?:(?:dt|level|message|service|env|release|user_id|trace_id|span_id|logger|url|screen)$|flag\.)/;

/** The data of an item (`type`: "log", "error", "event"…) redacted, with the ids and the SDK's fields intact. */
export function redactItem(type: unknown, data: unknown, policy: Policy): unknown {
	const clean = redact(data, policy, type === 'log' ? OWN : undefined);
	const ids = typeof type === 'string' && Object.hasOwn(IDS, type) ? IDS[type]! : [];
	for (const [path, shape] of ids) {
		const value = dig(data, path);
		if (typeof value !== 'string' || !shape.test(value)) continue;
		const parent = path.length === 1 ? clean : dig(clean, path.slice(0, -1));
		const last = path[path.length - 1]!;
		if (parent && typeof parent === 'object' && Object.hasOwn(parent, last))
			(parent as Record<string, unknown>)[last] = value;
	}
	return clean;
}
