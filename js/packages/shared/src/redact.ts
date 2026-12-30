/**
 * What never leaves the app (https://fita.sh/docs/sdk, "What never leaves the app"): every log, error and event
 * goes through here before entering the queue. Two layers:
 *
 *   - **credentials**: password, secret, token, API key, private key, credential, `authorization`, cookie and CSRF,
 *     anywhere in the field name; and, in every text, `Bearer …`, a JWT, the value of an address parameter with a
 *     secret name (`?token=…`) and that of a field of an object that was turned into text (`redact-objects.ts`).
 *     No comparable SDK sends these by default, and a leak here is a customer's credential in the hands of whoever
 *     reads the log. `Bearer …` and a JWT have no option that releases them;
 *   - **personal data**: CPF, CNPJ, card and CVV, as a whole word of the field name and by format in every text (a
 *     card that passes Luhn, a CPF and a CNPJ with the right check digits). `patterns: false` turns off the search
 *     by format.
 *
 * What can't be a secret stays: `true`, `false` and a count of tokens (`prompt_tokens: 812`). And `allow` lets any
 * exact name through, credentials included, with a warning (the contract's version 2, in `contract/redact.json`).
 *
 * The field name goes through the same text search. It is compared without case and without `-` and `_`
 * (`accessToken`, `X-Api-Key`, `user_password`). And the size is capped: text up to 32 KB, 10 levels, 200 fields
 * per object (in a log, not counting the SDK's own), 100 items per list and 50 thousand objects in all.
 */

import { fieldName, hasFields, hideArgument, isArgument, isOperation } from './mongoose-log.ts';
import { commandOf, hideDocumentField, isDocumentField } from './command-log.ts';
import { hideDriverText, hidePasswords, type Known } from './driver-text.ts';
import {
	hasQuery,
	hidePiece,
	isBind,
	isGorm,
	isListed,
	waitsForParameters,
	isQueryField,
	isQueryLogger
} from './query-log.ts';
import { SPACE } from './space.ts';
import { bareValue, type Cover, hideFields, REDACTED } from './redact-objects.ts';
import { plainError } from './error-details.ts';
import { attempt, UNREADABLE } from './safe.ts';
import { cut } from './text.ts';
import { hideTokens } from './tokens.ts';
import { short } from './trail.ts';

export { bareValue, REDACTED };

/** The names of credentials, which count anywhere in the field name (`accesstoken`). */
const CREDENTIALS = [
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

/**
 * The names of personal data, which count as a whole word of the field name: `card_number` and `cardNumber`, and not
 * `discard`. The last three are the ones people write together.
 */
const PERSONAL =
	/^(?:cart(?:ao|oes)|cards?|cvvs?|cpfs?|cnpjs?|creditcards?|debitcards?|cardnumbers?)$/;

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
	/** Exact names that may go through, credentials included: the value goes out in the clear. */
	allow?: string[] | undefined;
	/** Looks for CPF, CNPJ and card numbers in every text. On by default. */
	patterns?: boolean | undefined;
};

export type Policy = {
	/** Is the value hidden by the field name? Without the value, or with a text, the name alone decides. */
	isSecretName: (name: string, value?: unknown) => boolean;
	/** The same for a parameter in a text (`?code=…`), whose list of names is longer. */
	isSecretParam: (name: string, value: string) => boolean;
	patterns: boolean;
	/** The names in `allow` that are a credential's: the app chose to send them, and the SDK warns. */
	released: string[];
};

const normalize = (name: string) => name.toLowerCase().replace(/[^a-z0-9]/g, '');

const isCredential = (n: string) => CREDENTIALS.some((item) => n.includes(item));

/** The words of a name: `cardNumber`, `CPFCliente` and `user.card_2` have `card`, `cpf` and `card`. */
const words = (name: string) =>
	name
		.replace(/([a-z])([A-Z])/g, '$1 $2')
		.replace(/([A-Z])([A-Z][a-z])/g, '$1 $2')
		.toLowerCase()
		.split(/[^a-z]+/);

/** What the built-in lists say of the names already seen: an app writes the same few in every log. */
const seenNames = new Map<string, boolean>();
/** The names come from outside too: neither many of them nor a long one may hold memory. */
const MAX_NAMES = 1000;
const MAX_NAME_LENGTH = 64;

/** Is it a credential's name, or one with a word of a person's documents or card? `n` is the name normalized. */
function isBuiltIn(name: string, n: string): boolean {
	const seen = seenNames.get(name);
	if (seen !== undefined) return seen;
	const is = isCredential(n) || words(name).some((w) => PERSONAL.test(w));
	if (name.length <= MAX_NAME_LENGTH) {
		if (seenNames.size >= MAX_NAMES) seenNames.clear();
		seenNames.set(name, is);
	}
	return is;
}

/**
 * Can't the value be a secret? `hasPassword: true`, and a count: a number under `tokens`, in the plural, with nothing
 * else of a credential in the name. Any other number may be one (`reset_token: 482913`).
 */
function harmless(name: string, value: unknown, isSecret: (rest: string) => boolean): boolean {
	if (typeof value === 'boolean') return true;
	if (typeof value !== 'number' && typeof value !== 'bigint') return false;
	const all = words(name);
	const rest = all.filter((w) => w !== 'tokens');
	return rest.length < all.length && !isSecret(rest.join(''));
}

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

	const allowed = new Set<string>();
	const released: string[] = [];
	for (const name of Array.isArray(o.allow) ? o.allow : []) {
		if (typeof name !== 'string') continue;
		const n = normalize(name);
		if (n === '') continue;
		allowed.add(n);
		if (isCredential(n)) released.push(name);
	}

	// what the app chose comes first: the name it lets through, and the one it hides whatever the value
	const chosen = (name: string, n: string): boolean | undefined => {
		if (allowed.has(n)) return false;
		if (added.some((item) => n.includes(item)) || expressions.some((p) => safeTest(p, name)))
			return true;
		return undefined;
	};

	return {
		isSecretName: (name, value) => {
			const n = normalize(name);
			return chosen(name, n) ?? (isBuiltIn(name, n) && !harmless(name, value, isCredential));
		},
		isSecretParam: (name, value) => {
			if (!isSecretParam(name)) return false;
			const n = normalize(name);
			// Ecto's time to read the rows, whose name has `code` in it
			const isTime = n === 'decode' && TIME.test(value);
			return chosen(name, n) ?? !(isTime || harmless(name, bareValue(value), isSecretParam));
		},
		patterns: o.patterns !== false,
		released
	};
}

const TIME = /^\d+(?:\.\d+)?(?:ms|[uµμn]?s)$/;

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
const PARAM = new RegExp(`(?:^|[?&;\\n\\r]|${SPACE})([a-z0-9_-]*)=`, 'gi');
const SECRET_WORD = /token|key|senha|secret|password|passwd|code|signature|sig|auth/i;
// an unusual space is part of the value: nobody knows which side of it the secret is on
const PARAM_VALUE = /[^&# \t\n\r"']*/y;
// what belongs to an object: the quoted value (`code="…"`), and what `hideFields` has already hidden
const NOT_PARAM = /\\*["']|\[redacted\](?=[,}\])"' \t\n\r&#]|$)/y;

/** Is this the name of a secret parameter? */
export const isSecretParam = (name: string): boolean => SECRET_WORD.test(name);

/** The text with the value of every parameter with a secret name hidden. */
function hideParams(text: string, policy: Policy, cover?: Cover): string {
	let out = '';
	let from = 0;
	PARAM.lastIndex = 0;
	for (let m = PARAM.exec(text); m; m = PARAM.exec(text)) {
		NOT_PARAM.lastIndex = PARAM.lastIndex;
		if (!isSecretParam(m[1]!) || NOT_PARAM.test(text)) continue;
		PARAM_VALUE.lastIndex = PARAM.lastIndex;
		PARAM_VALUE.test(text);
		const value = text.slice(PARAM.lastIndex, PARAM_VALUE.lastIndex);
		if (!policy.isSecretParam(m[1]!, value)) continue;
		out += text.slice(from, PARAM.lastIndex) + (cover ? cover(value) : REDACTED);
		from = PARAM_VALUE.lastIndex;
		// the next one's separator isn't part of the value
		PARAM.lastIndex = from;
	}
	return from === 0 ? text : out + text.slice(from);
}

// ----- the secrets, before what reads the text as a statement -----

// It stands for a character of a secret: a letter for whoever reads the text, and one that no text has.
const FILL = '\ufdd0';
const FILLED = /\ufdd0+/g;
// what a quote, a bracket, a comma or a space says of the text around it stays
const PIECE = /[^\s\u0085"'`\\$()[\]{}<>,;|*%?]+/g;
const NUMBER = /^\d+(?:\.\d+)?$/;

// what is between quotes or brackets is all of it the secret's; with none, a word may be the statement's
const CLOSED = /^\\*["'[{]/;

const fill: Cover = (value) => {
	if (NUMBER.test(value)) return value;
	const isWhole = CLOSED.test(value);
	return value.replace(PIECE, (piece) =>
		(isWhole && piece !== 'redacted') || /\d/.test(piece) ? FILL.repeat(piece.length) : piece
	);
};

// `api_key: 8S-4932-…` and `token = 8S-4932-…`: with a space there, the value may be prose or a column
const SPACED = new RegExp(`(^|[^\\w-])([\\w-]+)${SPACE}*[:=]${SPACE}*`, 'g');
const SPACED_VALUE = /[^\s\u0085"'`\\$()[\]{}<>,;|*%?:=@&#]+/y;
// a number in it that isn't the end of a name (`t1.token`): in a statement, it is hidden
const LOOSE_NUMBER = /^\d|[^\w.]\d/;
/** From this size on, a word with letters and digits isn't prose; before a `(`, it is the name of a function. */
const MIN_SECRET = 16;
const isSecretWord = (value: string, next: string | undefined): boolean =>
	value.length >= MIN_SECRET && next !== '(' && /\d/.test(value) && /[A-Za-z]/.test(value);

/** The text with the values `isOne` accepts, among those of a secret name and one word, covered. */
function hideSpaced(
	text: string,
	policy: Policy,
	isOne: (value: string, next: string | undefined) => boolean,
	cover: Cover
): string {
	let out = '';
	let from = 0;
	SPACED.lastIndex = 0;
	for (let m = SPACED.exec(text); m; m = SPACED.exec(text)) {
		const start = SPACED.lastIndex;
		SPACED_VALUE.lastIndex = start;
		const value = SPACED_VALUE.exec(text)?.[0];
		// the value may be the next name
		SPACED.lastIndex = Math.max(start - 1, m.index + 1);
		if (!value || !isOne(value, text[start + value.length]) || !policy.isSecretName(m[2]!))
			continue;
		out += text.slice(from, start) + cover(value);
		from = SPACED.lastIndex = start + value.length;
	}
	return from === 0 ? text : out + text.slice(from);
}

/** The text with every secret that has a number in it filled, so that nothing sees the number. */
function fillSecrets(text: string, policy: Policy): string {
	if (!/[:=]/.test(text)) return text;
	const out = hideParams(hideFields(text, policy.isSecretName, fill), policy, fill);
	const isRead = (value: string) => !NUMBER.test(value) && LOOSE_NUMBER.test(value);
	return hideSpaced(out, policy, isRead, (value) => FILL.repeat(value.length));
}

/**
 * What `read` leaves of a text, with each secret in it seen whole. `read` hides the values of a statement, and takes a
 * number out of the middle of a secret (`token=8S-4932-joRp…`): what is left would no longer be known as one. In a
 * span's query the mark is `?`, and what else the redaction hides comes after.
 */
export function aroundSecrets(
	text: string,
	policy: Policy,
	read: (text: string) => string,
	mark: string = REDACTED
): string {
	const tokens = hideTokens(text);
	const whole = tokens.includes('://') ? hidePasswords(tokens) : tokens;
	const out = read(whole);
	const filled = out === whole ? whole : fillSecrets(whole, policy);
	if (filled === whole) return out;
	const hidden = read(filled);
	return (mark === REDACTED ? hideSecrets(hidden, policy) : hidden).replace(FILLED, mark);
}

/** The secrets of a text, by the name of the field or of the parameter, and the documents. */
function hideSecrets(text: string, policy: Policy): string {
	const { isSecretName, patterns } = policy;
	let out = text;
	if (/[:=]/.test(out)) {
		out = hideFields(out, isSecretName);
	}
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
	if (out.includes('=')) out = hideParams(out, policy);
	return /[:=]/.test(out) ? hideSpaced(out, policy, isSecretWord, () => REDACTED) : out;
}

/**
 * The text without credentials (`Bearer` and the JWT, always; the field and the parameter with a secret name), without
 * what a driver writes, and without card, CPF and CNPJ when `patterns` is on. The order matters: a document or a
 * number replaced in the middle of a token would break it apart, and in `authorization:Bearer abc` the field and the
 * parameter only go up to the space.
 */
export function redactText(value: string, policy: Policy, known?: Known): string {
	const text = value.length > MAX_STRING ? `${cut(value, MAX_STRING)}…` : value;
	return hideSecrets(
		aroundSecrets(text, policy, (it) => hideDriverText(it, known)),
		policy
	);
}

const MAX_STEP = 300;
// an unusual space may be part of a secret, and as a plain one it would end it before the redaction
const ASCII_SPACES = /[ \t\n\v\f\r]+/g;

/**
 * The text of a log as a step of the trail. What a driver writes in it is hidden first: in one line and cut, a password
 * would lose the `@` that ends it, and Postgres's lines the break that starts them, and the redaction before sending
 * would let them through. `logger` says when the text is an ORM's query.
 */
export function logStep(text: string, policy: Policy, logger?: string): string {
	const known = { query: isQueryLogger(logger) };
	const read = (it: string) => hideDriverText(it, known);
	return short(aroundSecrets(cut(text, MAX_STRING), policy, read), MAX_STEP, ASCII_SPACES);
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

// what MongoDB says of a document that does not pass the collection's validation: the value it had
const CONSIDERED = /^(?:failingDocumentId|consideredValues?)$/;

const isEmpty = (value: unknown): boolean =>
	value == null || typeof value === 'boolean' || (Array.isArray(value) && value.length === 0);

const MYSQL_CLASS = /my_?sql|mariadb/i;

/** The error of a MySQL or MariaDB driver: its number with its state, its code, or its class. */
function isMysqlError(error: Record<string, unknown>): boolean {
	const has = (name: string) => error[name] ?? error[`error.${name}`];
	const code = has('code');
	if (typeof code === 'string' && /^ER_[A-Z]/.test(code)) return true;
	if (typeof has('errno') === 'number' && typeof has('sqlState') === 'string') return true;
	const { name, type, stack } = error;
	return (
		[name, type].some((item) => typeof item === 'string' && MYSQL_CLASS.test(item)) ||
		(typeof stack === 'string' && /[\\/](?:mysql2?|mariadb)[\\/]/.test(stack))
	);
}

/** Is the item about an error of MySQL or MariaDB? What the app wrote beside it repeats the same statement. */
function isMysqlItem(data: unknown): boolean {
	const isOne = (value: unknown): boolean =>
		value !== null && typeof value === 'object' && isMysqlError(value as Record<string, unknown>);
	const frames = dig(data, ['exception', 'values']);
	const chain: unknown[] = Array.isArray(frames) ? (frames as unknown[]).slice(0, MAX_ITEMS) : [];
	return (
		[data, dig(data, ['error']), dig(data, ['err']), dig(data, ['extra'])].some(isOne) ||
		chain.some((value) => {
			const list = dig(value, ['stacktrace', 'frames']);
			return (
				isOne(value) ||
				(Array.isArray(list) &&
					(list as unknown[]).slice(-MAX_ITEMS).some((frame) =>
						['filename', 'module'].some((name) => {
							const text = dig(frame, [name]);
							return typeof text === 'string' && MYSQL_CLASS.test(text);
						})
					))
			);
		})
	);
}

/**
 * A copy of the value that can become JSON, already without what must not leave. Never throws: what can't be read (a
 * getter that throws, a cycle, `BigInt`) becomes text or disappears. The `own` fields, at the first level, don't
 * count towards the field cap.
 *
 * `known` is what the item says of its texts: that the logger is an ORM's, or that the database is MySQL.
 */
export function redact(value: unknown, policy: Policy, own?: RegExp, known: Known = {}): unknown {
	const seen = new WeakSet<object>();
	let objects = 0;

	const walk = (v: unknown, depth: number, known: Known): unknown => {
		if (v == null || typeof v === 'boolean') return v;
		if (known.argument && (typeof v !== 'object' || !hasFields(v)))
			return typeof v === 'function' ? undefined : '?';
		if (typeof v === 'number') return Number.isFinite(v) ? v : String(v);
		if (typeof v === 'string') return redactText(v, policy, known);
		if (typeof v === 'bigint') return v.toString();
		if (typeof v === 'function' || typeof v === 'symbol') return undefined;
		if (typeof v !== 'object') return undefined;
		if (depth >= MAX_DEPTH || ++objects > MAX_OBJECTS) return '[…]';
		if (seen.has(v)) return '[circular]';
		seen.add(v);
		try {
			if (v instanceof Date) return Number.isNaN(v.getTime()) ? null : v.toISOString();
			if (v instanceof Error) {
				return walk(plainError(v), depth, known);
			}
			if (Array.isArray(v) || v instanceof Set) {
				const items = firstOf(v as Iterable<unknown>, MAX_ITEMS);
				return items.map((item) => walk(item, depth + 1, known) ?? null);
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
			const fields =
				v instanceof Map ? Object.fromEntries(entries) : (v as Record<string, unknown>);
			const names = entries.map(([k]) => k);
			const inside = !known.mysql && isMysqlError(fields) ? { ...known, mysql: true } : known;
			const isQuery = known.query || hasQuery(fields, names);
			const areListed = depth === 0 && waitsForParameters(fields['message'] ?? fields['msg']);
			const gorm = isGorm(fields);
			const command = commandOf(fields, names);
			const isMongoose = !known.argument && isOperation(fields, names);
			for (const [k, val] of entries) {
				const isHidden =
					((isQuery || areListed) && isBind(k) && !isEmpty(val)) ||
					(areListed && isListed(k, val) && !isEmpty(val)) ||
					CONSIDERED.test(k) ||
					policy.isSecretName(k, val);
				// only the query's own fields are read as one, and in an ORM's logger the message too
				const isField = isQuery && isQueryField(k) && (gorm || !inside.query);
				const isArg = isMongoose && isArgument(k);
				const its: Known = isArg
					? { ...inside, argument: true }
					: isField
						? { ...inside, query: true, gorm: gorm || inside.gorm === true }
						: inside;
				const piece =
					command !== undefined && isDocumentField(k) && !isEmpty(val)
						? hideDocumentField(val, command)
						: isQuery && k === 'where' && typeof val === 'string'
							? // a database's sentence in it is read before the piece takes the number that tells which database it is
								aroundSecrets(val, policy, (text) =>
									hidePiece(hideDriverText(text, { ...inside, query: false }))
								)
							: val;
				const clean = isHidden
					? REDACTED
					: isArg && typeof val === 'string'
						? hideArgument(val)
						: walk(piece, depth + 1, its);
				// the name is the app's text as much as the value is
				if (clean !== undefined) out[redactText(known.argument ? fieldName(k) : k, policy)] = clean;
			}
			return out;
		} catch {
			return UNREADABLE;
		} finally {
			seen.delete(v);
		}
	};

	return walk(value, 0, known);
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
	const known = attempt<Known>(
		() => ({
			mysql: isMysqlItem(data),
			query: type === 'log' && isQueryLogger(dig(data, ['logger']))
		}),
		{}
	);
	const clean = redact(data, policy, type === 'log' ? OWN : undefined, known);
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
