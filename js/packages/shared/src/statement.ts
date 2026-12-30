/**
 * A statement in a text: what tells one from the words of an app, and the values written in it, which go
 * (contract/driver_text.json, `statements`). What repeats one is in `driver-text.ts`, and what logs one in `query-log.ts`.
 *
 * Only searches that go forward, with no expression that can go back: the text comes from outside.
 */

import { closing, REDACTED } from './redact-objects.ts';
import { WIDE } from './space.ts';

/** Where `mark` is from `from` on, or the end of the text. */
export type Seek = (mark: string | RegExp, from: number) => number;

/**
 * The search of one text, which only goes forward: a mark already found further on, or that is in no other place, isn't
 * looked for again. Without this, a text with the same beginning thousands of times would be read to the end each time.
 */
export function seeker(text: string): Seek {
	const found = new Map<string | RegExp, number>();
	return (mark, from) => {
		let at = found.get(mark) ?? -1;
		if (at < from) {
			at = typeof mark === 'string' ? text.indexOf(mark, from) : find(mark, text, from);
			if (at < 0) at = text.length;
			found.set(mark, at);
		}
		return at;
	};
}

export function find(pattern: RegExp, text: string, from: number): number {
	pattern.lastIndex = from;
	return pattern.exec(text)?.index ?? text.length;
}

/** The end of what `pattern` (sticky) matches at `at`, or `at` when it doesn't. */
export function after(pattern: RegExp, text: string, at: number): number {
	pattern.lastIndex = at;
	return pattern.test(text) ? pattern.lastIndex : at;
}

/**
 * The last `mark` between `from` and `to`, or -1. It reads nothing before `from`: a mark that isn't there would be
 * looked for up to the beginning of the text, each time.
 */
export function lastIn(text: string, mark: string, from: number, to: number): number {
	const at = text.slice(from, to).lastIndexOf(mark);
	return at < 0 ? -1 : from + at;
}

/** How long what may be a word or a name is, at most. */
export const SHORT = 300;
export const NAME: RegExp = /^[\w.$ -]+$/;

// a space, or one written out, as in a `repr`
const _ = String.raw`(?:[\s\u0085]|\\[nrt])`;
export const GAP: string = `${_}{1,20}`;
export const MAYBE: string = `${_}{0,20}`;
// `"public"."full name"`, users, `shop`.`users`, [users]
export const TABLE: string = String.raw`(?:"[^"\n]{1,100}"|\x60[^\x60\n]{1,100}\x60|\[[^\]\n]{1,100}\]|[^\s\u0085"\x60([]){1,300}`;
export const ALIAS: string = String.raw`(?:${GAP}(?:as${GAP})?(?:\w{1,60}|"[^"\n]{1,60}"|\x60[^\x60\n]{1,60}\x60|\[[^\]\n]{1,60}\]))?`;

/** What MySQL, SQLite and Postgres take between the first word and the table: `update or ignore t`, `delete quick from t`. */
export const UPDATE: string = `update${GAP}(?:(?:or${GAP}(?:abort|fail|ignore|replace|rollback)|low_priority|ignore|only)${GAP}){0,2}`;
export const DELETE: string = `delete(?:${GAP}(?:low_priority|quick|ignore)){0,3}${GAP}from${GAP}(?:only${GAP})?`;
export const REPLACE: string = `replace(?:${GAP}(?:low_priority|delayed))?`;
const WORDS = new RegExp(
	String.raw`\b(?:merge(?=${GAP}into\b)|update(?=${GAP}(?:(?:or|low_priority|ignore|only)\b|[^\n]{1,300}?\bjoin\b))|delete(?=${GAP}(?:low_priority|quick|ignore|from${GAP}only)\b)|replace(?=${GAP}(?:low_priority|delayed)\b)|insert(?=${GAP}(?:\w{1,20}${GAP}){0,3}into${GAP}\S{1,300}${GAP}as\b))`,
	'gi'
);
/** The text with `x` in the place of the first word of a `merge` and of the statements with more words than the plain ones. */
export const blankWords = (text: string): string =>
	text.replace(WORDS, (word) => 'x'.repeat(word.length));

/** The beginning of a statement. The first word is not enough: "select a plan" and "update the app" are not one. */
const STATEMENT = new RegExp(
	MAYBE +
		`(?:${[
			String.raw`(?:insert(?:${GAP}\w{1,20}){0,3}|${REPLACE})${GAP}into${GAP}${TABLE}${MAYBE}(?:\(|(?:as|values|select|with|default|set|overriding)\b)`,
			String.raw`merge${GAP}into${GAP}${TABLE}${ALIAS}${GAP}using\b`,
			String.raw`update${GAP}[^\n]{1,300}?${GAP}set${GAP}[^\s\u0085=]{1,300}${MAYBE}=`,
			String.raw`${DELETE}${TABLE}${ALIAS}${GAP}(?:where|using|order|limit|returning)\b`,
			String.raw`with${GAP}(?:recursive${GAP})?${TABLE}${MAYBE}(?:\([^()]{1,1000}\)${MAYBE})?as${MAYBE}(?:(?:not${GAP})?materialized${MAYBE})?\(`,
			String.raw`do${GAP}(?:cast|convert|sleep|get_lock|release_lock|json_\w{1,30})\(`,
			String.raw`call${GAP}[\w.]{1,300}\(`,
			String.raw`(?:create|alter)${GAP}(?:user|role)${GAP}[^\n]{1,300}?(?:password|identified)\b`,
			String.raw`(select)(?=${_})`
		].join('|')})`,
	'iy'
);
/** What a `select` starts with when it reads from no table: a literal, a function or an operation. */
const SELECTED = new RegExp(
	GAP +
		`(?:${[
			String.raw`\\?['"$]`,
			String.raw`\(${MAYBE}(?:['"\d(]|select\b)`,
			String.raw`\d[\w.]{0,300}(?:${MAYBE}(?:[,)]|::)|${GAP}(?:as\b|[-+*/%]${GAP}['"\d]))`,
			String.raw`[\w.]{1,300}(?:${MAYBE}(?:[,(=<>|]|!=|::)|${GAP}[+*/%~]${GAP})`
		].join('|')})`,
	'iy'
);
const FROM = new RegExp(String.raw`${_}from${GAP}["\x60[(\\A-Za-z_${WIDE}]`, 'gi');
export const FIRST_WORD: RegExp =
	/(?:insert|replace|merge|update|delete|with|do|call|create|alter|select)(?=[\s\u0085]|\\[nrt])/gi;

type IsStatement = (at: number, before?: number) => boolean;

/** Does a statement start at `at`? The table of a `select` comes `before` what follows the statement. */
export function statements(text: string): IsStatement {
	let table = -1;
	return (at, before = text.length) => {
		STATEMENT.lastIndex = at;
		const found = STATEMENT.exec(text);
		if (!found?.[1]) return found !== null;
		const from = STATEMENT.lastIndex;
		if (after(SELECTED, text, from) > from) return true;
		if (table < from) table = find(FROM, text, from);
		return table < before;
	};
}

/** What a quote is part of the value before: `'O'Brien'`, which nobody escaped. */
export const IN_VALUE: RegExp = new RegExp(`[A-Za-z0-9_${WIDE}]`);
const ANY_IN_VALUE = new RegExp(IN_VALUE, 'g');
const VALUE_STOP = { "'": /['\\]/g, '"': /["\\]/g };
const LINE_END = /\n/g;
const NUMBER = /\.?\d[\w.]*/y;
const EXPONENT = /[+-]\d+/y;
/** The pieces of a statement: what opens a value, a placeholder, a number, and the words, whose digits stay. */
const PIECE = new RegExp(
	String.raw`['"[\]{]|\\[nrt]|\$(?:[A-Za-z_${WIDE}][\w${WIDE}]*)?\$|[$?:]\d+|#?\.?\d|[A-Za-z_$@#${WIDE}][\w$@#${WIDE}]*(?:\.\d\w*)?`,
	'g'
);

/** Is it a name, and not the value of who mixed up the quotes? */
export const isName = (text: string, from: number, to: number): boolean =>
	to - from <= SHORT && NAME.test(text.slice(from, to));

/** Does the quote at `at` close the value? */
export const closes = (text: string, at: number): boolean => !IN_VALUE.test(text[at + 1] ?? '');

/** The end of the number at `at`: `1.5`, `0xFF`, `1e-5`. */
export function numberEnd(text: string, at: number): number {
	const end = after(NUMBER, text, at);
	const exponent = /e/i.test(text[end - 1]!) && !/^0x/i.test(text.slice(at, at + 2));
	return exponent ? after(EXPONENT, text, end) : end;
}

const AFTER_ESCAPE = /(?:^|[^\w$])escape(?:[\s\u0085]|\\[nrt]){0,20}$/i;

/** `like '%a%' escape '\'`: right after that word, the backslash is the whole value, and escapes no quote. */
export function isEscapeMark(text: string, from: number, quote: string): boolean {
	return (
		text[from] === '\\' &&
		text[from + 1] === quote &&
		text[from + 2] !== quote &&
		AFTER_ESCAPE.test(text.slice(Math.max(0, from - 50), from - 1))
	);
}

/** The end of a value between quotes: `''` and `\'` are part of it. */
function valueEnd(text: string, from: number, quote: string): number {
	const stop = VALUE_STOP[quote as keyof typeof VALUE_STOP];
	if (isEscapeMark(text, from, quote)) return from + 1;
	let at = find(stop, text, from);
	while (at < text.length) {
		if (text[at] === '\\' || text[at + 1] === quote) at += 2;
		else if (closes(text, at)) return at;
		else at++;
		at = find(stop, text, at);
	}
	return text.length;
}

/** What Go puts between the statement and the error, `insert …: Error 1062 (23000): Duplicate entry …`. */
export const SAID: RegExp =
	/: (?=Error \d{4}(?: \(\w{5}\))?: |ERROR: |ERROR \d{4} |pq: |SQLSTATE\[|SQL logic error|near "|no such (?:table|column): |(?:UNIQUE|NOT NULL|CHECK|FOREIGN KEY) constraint failed)/g;
/** Where a value that never closes ends. */
type Unclosed = (from: number) => number;
type Scan = {
	/** Where a value that never closes ends. The end of the text, when nobody says. */
	unclosed?: Unclosed;
	/** Stops at the bracket that closes the one the statement is in. */
	bracket?: boolean;
	/** The log of a query, with its parameters written after it, and how long it took. */
	log?: boolean;
	/** The ORM writes its values between double quotes, unless its names are: where the table is between them. */
	texts?: boolean;
	/** Where the statement starts, when `from` is further on. */
	start?: number;
};
/** Hides the values from `from` to `to`, and says where it stopped. */
type HideIn = (from: number, to: number, scan?: Scan) => number;
/** Hides everything from `from` to `to`. */
type Cover = (from: number, to: number) => void;

// the list or the object with the parameters: ` [["email", "ana"]]`, ` ["ana", 7]`, ` {"bindings": […]}`. A name of
// SQL Server is between brackets too, and starts with a letter: `from [users]`
const PARAMETERS =
	/[\s\u0085](?:\[(?=[\s\u0085]{0,20}(?:\\?["'`]|[\d[{(<~%#-]|(?:nil|null|none|true|false)\b))|\{(?=[\s\u0085]{0,20}\\?["']))/giy;
/** What a mobile app writes before the list, whose values may have no quotes: `… = ? args: [ana, 41]`. */
const LABEL =
	/[^\w](?:args|bindArgs|arguments|params|parameters|bindings)[\s\u0085]{0,2}(?::|=>?)?[\s\u0085]{0,2}$/i;
/** The mark of a parameter: `?`, `$1`, `%s`, `%(name)s`, `:name`, `@name`. */
export const PLACEHOLDER: RegExp = /\?|\$\d|%s|%\(\w|[\s\u0085(=,]:[a-z]|@\w/gi;
const TOOK = new RegExp(String.raw`\d+(?:\.\d+)?(?:ms|[uµμn]?s)(?![\w${WIDE}])`, 'y');

const TABLE_AT = new RegExp(`\\b(?:from|into|update|join|table)${GAP}`, 'gi');

/** What comes before the name of the first table, from `from` on: a quote, or something else. */
function beforeTable(text: string, at: number): string {
	const quoteAt = (end: number) => (text[end] === '\\' ? text[end + 1]! : text[end]!);
	return quoteAt(after(UPDATED, text, at)) === '`' ? '`' : quoteAt(after(TABLE_START, text, at));
}
const UPDATED = new RegExp(UPDATE, 'iy');
const TABLE_START = new RegExp(`(?:from|into|update|join|table)${GAP}`, 'iy');

/** Is the name of the query's first table between `quote`? */
export function hasTableIn(text: string, quote: string): boolean {
	const at = find(TABLE_AT, text, 0);
	return at < text.length && beforeTable(text, at) === quote;
}

/**
 * The text with the values of its statements hidden, which `each` finds. In `mysql`, what is between double quotes is
 * a text, and never a name, and so it is where the table's name is between backticks.
 */
export function hideValues(
	text: string,
	each: (hideIn: HideIn, cover: Cover) => void,
	mysql = false
): string {
	const seek = seeker(text);
	let areTexts = mysql;
	const hidden: [number, number][] = [];
	const cover: Cover = (from, to) => {
		if (to > from) hidden.push([from, to]);
	};

	/** Hides the value of the quote at `open`, and says what comes after it. */
	const hideQuoted = (open: number, unclosed: Unclosed): number => {
		const from = open + 1;
		const quote = text[open]!;
		const isText = quote === "'" || areTexts;
		const escaped = quote === '"' && text[open - 1] === '\\';
		let end: number;
		if (!escaped) end = isText ? valueEnd(text, from, quote) : text.indexOf('"', from);
		else if (isText) {
			// in a JSON, a quote of the value has more backslashes than the one that ends it
			let mark = open;
			while (text[mark - 1] === '\\') mark--;
			const past = closing(text, from, text.slice(mark, from));
			end = past < 0 ? past : past - (from - mark);
		} else {
			end = text.indexOf('\\"', from);
			while (end > from && text[end - 1] === '\\') end--;
		}
		if (end < 0) end = text.length;
		if (end === text.length) {
			// the quote that ends an `inspect`, with nothing after it
			if (find(ANY_IN_VALUE, text, from) === end) return end;
			end = unclosed(from);
		}
		if (isText || !isName(text, from, end)) cover(from, end);
		while (escaped && text[end] === '\\') end++;
		return text[end] === quote ? end + 1 : end;
	};

	/**
	 * Hides the parameters that open right before `from`, up to what closes the last of them in the line, or in the text
	 * for an `inspect` in more than one. Past the end of the statement too: what looks like one may be in a parameter.
	 */
	const hideParameters = (from: number): number => {
		const close = text[from - 1] === '[' ? ']' : '}';
		const line = /[\s\u0085]/.test(text[from] ?? '') ? text.length : find(LINE_END, text, from);
		const at = lastIn(text, close, from, line);
		const end = at < from ? line : at;
		cover(from, end);
		return Math.min(end + 1, text.length);
	};

	each(
		(
			from,
			to,
			{
				unclosed = () => text.length,
				bracket = false,
				log = false,
				texts = false,
				start = from
			} = {}
		) => {
			const table = mysql ? to : seek(TABLE_AT, start);
			const name = table < to ? beforeTable(text, table) : '';
			areTexts = mysql || name === '`' || (texts && name !== '"');
			let depth = 1;
			let last = from;
			PIECE.lastIndex = from;
			for (let m = PIECE.exec(text); m && m.index < to; m = PIECE.exec(text)) {
				const piece = m[0];
				let at = m.index;
				let end = PIECE.lastIndex;
				if (
					log &&
					(piece === '[' || piece === '{') &&
					(after(PARAMETERS, text, at - 1) >= at ||
						(piece === '[' &&
							LABEL.test(text.slice(Math.max(start, at - 24), at)) &&
							seek(PLACEHOLDER, start) < at))
				) {
					end = hideParameters(end);
				} else if (piece === '[') depth++;
				else if (piece === ']') {
					if (--depth === 0 && bracket) return end;
				} else if (piece === "'" || piece === '"') end = hideQuoted(at, unclosed);
				else if (piece[0] === '$' && piece.endsWith('$')) {
					if (piece.length === 1) continue;
					const close = text.indexOf(piece, end);
					end = close < 0 ? unclosed(end) : close + piece.length;
					cover(at, end);
				} else if (piece[0] === ':' && at > from && IN_VALUE.test(text[at - 1]!)) {
					// `a[1:3]`
					end = numberEnd(text, at + 1);
					cover(at + 1, end);
				} else if (/^#?\.?\d/.test(piece)) {
					if (piece[0] === '#') at++;
					end = log ? after(TOOK, text, at) : at;
					if (end === at) cover(at, (end = numberEnd(text, at)));
				}
				PIECE.lastIndex = last = end;
			}
			return Math.max(to, last);
		},
		cover
	);
	// one rule may hide again what another one hid, or a piece of it, and that never comes back
	hidden.sort((a, b) => a[0] - b[0]);
	let out = '';
	let done = 0;
	for (const [from, to] of hidden) {
		if (from >= done) out += text.slice(done, from) + REDACTED;
		done = Math.max(done, to);
	}
	return done === 0 ? text : out + text.slice(done);
}
