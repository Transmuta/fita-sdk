/**
 * What a driver writes in a text and never leaves the app (contract/driver_text.json): the password in a connection
 * address (`postgres://shop:password@db/shop`), and the values of the row that a database quotes in the message of its error
 * (`Key (email)=(…) already exists.`), with the statement a library repeats beside it. The app repeats that text in its own errors and logs, so it is looked for in
 * every text, and no option lets it through.
 *
 * What says where it broke stays: the user and the host of the address, the constraint, the table and the columns.
 *
 * Only searches that go forward, with no expression that can go back: the text comes from outside.
 */

import { REDACTED } from './redact-objects.ts';

/** The text with what is between each `from` and `to` hidden. `next` gives them in order, or `undefined` at the end. */
function hide(text: string, next: (from: number) => [number, number] | undefined): string {
	let out = '';
	let done = 0;
	for (let span = next(0); span; span = next(done)) {
		out += text.slice(done, span[0]) + REDACTED;
		done = span[1];
	}
	return done === 0 ? text : out + text.slice(done);
}

/** Where `mark` is from `from` on, or the end of the text. */
type Seek = (mark: string, from: number) => number;

/**
 * The search of one text, which only goes forward: a mark already found further on, or that is in no other place, isn't
 * looked for again. Without this, a text with the same beginning thousands of times would be read to the end each time.
 */
function seeker(text: string): Seek {
	const found = new Map<string, number>();
	return (mark, from) => {
		let at = found.get(mark) ?? -1;
		if (at < from) {
			at = text.indexOf(mark, from);
			if (at < 0) at = text.length;
			found.set(mark, at);
		}
		return at;
	};
}

// ----- the address -----

// what ends an address in a text
const OUTSIDE = /[\s"'`<>]/g;
const USER_END = /[\s"'`<>/?#@:]/g;
const HOST_END = /[\s"'`<>/?#@]/g;
const PORT = /\d*(?=$|[/?#,;)\]}\s"'`<>])/y;

// a password with a space in it, which only a wrong address has: up to the `@`, near and on the same line
const WITH_SPACES = /[^\n"'`<>@]{1,100}@/y;

function find(pattern: RegExp, text: string, from: number): number {
	pattern.lastIndex = from;
	return pattern.exec(text)?.index ?? text.length;
}

/** The end of what `pattern` (sticky) matches at `at`, or `at` when it doesn't. */
export function after(pattern: RegExp, text: string, at: number): number {
	pattern.lastIndex = at;
	return pattern.test(text) ? pattern.lastIndex : at;
}

/** `scheme://user:password@host`: the password, which may have `/`, `:` and `@` in it when the app didn't encode it. */
function hidePasswords(text: string): string {
	const seek = seeker(text);
	let at = 0;
	let end = 0;
	return hide(text, (from) => {
		at = Math.max(at, from);
		for (let i = text.indexOf('://', at); i >= 0; i = text.indexOf('://', at)) {
			at = i + 3;
			const colon = find(USER_END, text, at);
			// `[::1]` is a host, and what comes after a host is its port
			if (text[colon] !== ':' || text[at] === '[') continue;
			const start = colon + 1;
			PORT.lastIndex = start;
			if (PORT.test(text)) continue;
			if (end < start) end = find(OUTSIDE, text, start);
			let last = seek('@', start);
			if (last >= end) {
				WITH_SPACES.lastIndex = start;
				if (WITH_SPACES.test(text)) return [start, (at = WITH_SPACES.lastIndex - 1)];
				// no `@` until the end of the address: no other one starts in it with a password
				at = end;
				continue;
			}
			for (let more = find(HOST_END, text, last + 1); text[more] === '@';)
				more = find(HOST_END, text, (last = more) + 1);
			at = last;
			if (last > start) return [start, last];
		}
		return undefined;
	});
}

// ----- the row -----

/** Where the line of `from` ends. In a `repr` or an `inspect`, the line break is written as `\n`. */
const lineEnd = (from: number, seek: Seek) => Math.min(seek('\n', from), seek('\\n', from));

/** The last `mark` of the line of `from`, or the end of the text: a value may have a line break in it. */
function lastOfLine(text: string, from: number, seek: Seek, mark: string): number {
	const at = text.lastIndexOf(mark, lineEnd(from, seek) - 1);
	return at >= from ? at : text.length;
}

/** Where the value that starts at `from` ends, or -1 when it isn't one. */
type End = (text: string, from: number, seek: Seek) => number;

/** The value goes up to the first of `marks`. Without one, it isn't a value. */
const upTo =
	(...marks: string[]): End =>
	(text, from, seek) => {
		const end = Math.min(...marks.map((mark) => seek(mark, from)));
		return end < text.length ? end : -1;
	};

/** The same, unless what is there is not a value (`isKept`): a word of SQL, the name of a column. */
const unless =
	(isKept: RegExp, end: End): End =>
	(text, from, seek) => {
		const to = end(text, from, seek);
		return to - from <= SHORT && isKept.test(text.slice(from, to)) ? -1 : to;
	};

/** The value goes up to the last `mark` of the line. */
const toLast =
	(mark: string): End =>
	(text, from, seek) =>
		lastOfLine(text, from, seek, mark);

const toLineEnd: End = (_text, from, seek) => lineEnd(from, seek);

/** The rest of the line, unless what is there, with no quotes around it, is a name and nothing else. */
const unlessNamed: End = (text, from, seek) => {
	if (/["'\\]/.test(text[from] ?? '')) return -1;
	const to = lineEnd(from, seek);
	const end = Math.min(after(NAME_RUN, text, from), to);
	const isAll = end === to || (/["'\\)\]},;:…]/.test(text[end]!) && closes(text, end));
	return isAll ? -1 : to;
};

/** The value goes up to the last parenthesis of the text. */
const toLastOfText: End = (text, from) => {
	const at = text.lastIndexOf(')');
	return at >= from ? at : text.length;
};

const keyEnd = upTo(
	') already exists',
	') is not present in',
	') is still referenced',
	') conflicts with'
);
const ROW_END = /\)\.?(?=$|[\n"'\\\]])/g;
// the quote that closes a piece of the query: the value can have quotes of its own
const NEAR_END = /"(?=$|[\s\\),.:;'\]}])/g;
const WORD = /^(?:[A-Za-z_]+|[^\w'"]+)$/;
const NAME = /^[\w.$ -]+$/;
const NAME_RUN = /[\w.$ -]*/y;
/** How long what may be a word or a name is, at most. */
const SHORT = 300;
/** How far the columns of a key go: `Key (email)=(`. */
const COLUMNS = 1000;
/** How far the value is from the start of a sentence with something in between: `for type integer: "`. */
const BETWEEN = 300;
/** The same for Prisma, which writes lines of the app's code there. */
const CODE = 2000;

type Sentence = {
	/** A character every one of these texts has. */
	sign: string;
	start: string;
	/** After `start` comes something and then this: `for type integer: "`. At most `within` characters further on. */
	then?: string;
	within?: number;
	/** The quote that opens the value, which a `repr` may have escaped. */
	quote?: string;
	end: End;
};

/** `column "…" does not exist`: a name stays, and the value of who mixed up the quotes doesn't. */
const missing = (what: string): Sentence => ({
	sign: '"',
	start: `${what} `,
	quote: '"',
	end: unless(NAME, upTo('" does not exist', '\\" does not exist'))
});

/** The value goes from the quote after `start` to the last one of the line. */
const quoted = (start: string, quote: string, then?: string): Sentence => ({
	sign: quote,
	start,
	...(then && { then }),
	quote,
	end: toLast(quote)
});

/** The sentences of the databases: what comes before the value, and where it ends. */
const SENTENCES: readonly Sentence[] = [
	// Postgres, in any language of the server: `Key (email)=(ana@example.com) already exists.`
	{
		sign: '(',
		start: ')=(',
		end(text, from, seek) {
			// only what is near: from the start of the text, each one would read it all again
			const before = text.slice(Math.max(0, from - COLUMNS), from - 3);
			const open = before.lastIndexOf(' (');
			if (open < 0 || before.includes('\n', open)) return -1;
			const end = keyEnd(text, from, seek);
			return end >= 0 ? end : lastOfLine(text, from, seek, ')');
		}
	},
	{
		sign: '(',
		start: 'Failing row contains (',
		end: (text, from) => find(ROW_END, text, from)
	},
	{ sign: '"', start: 'invalid input syntax for ', then: ': ', quote: '"', end: toLast('"') },
	{ sign: '"', start: 'invalid input value for ', then: ': ', quote: '"', end: toLast('"') },
	{ sign: '"', start: 'malformed array literal: ', quote: '"', end: toLast('"') },
	{ sign: '"', start: 'malformed record literal: ', quote: '"', end: toLast('"') },
	{ sign: '"', start: 'field value out of range: ', quote: '"', end: toLast('"') },
	{ sign: '"', start: 'value ', quote: '"', end: upTo('" is out of range', '\\" is out of range') },
	{
		sign: '"',
		start: ' at or near ',
		quote: '"',
		end: unless(WORD, (text, from) => find(NEAR_END, text, from + 1))
	},
	missing('column'),
	// SQLite
	{
		sign: '"',
		start: 'near ',
		quote: '"',
		end: unless(WORD, upTo('": syntax error', '\\": syntax error'))
	},
	{ sign: '"', start: 'unrecognized token: ', quote: '"', end: toLast('"') },
	// MySQL and MariaDB
	{
		sign: "'",
		start: 'Duplicate entry ',
		quote: "'",
		end(text, from, seek) {
			const end = lastOfLine(text, from, seek, "' for key");
			return end < text.length ? end : seek("' for key", from);
		}
	},
	{ sign: "'", start: 'Truncated incorrect ', then: ' value: ', quote: "'", end: toLast("'") },
	{ sign: "'", start: ' value: ', quote: "'", end: upTo("' for column", "' for function") },
	{ sign: "'", start: ' near ', quote: "'", end: upTo("' at line ") },
	// SQL Server
	{
		sign: '(',
		start: 'The duplicate key value is (',
		end: (_text, from, seek) => seek(').', from)
	},
	{ sign: "'", start: 'varchar value ', quote: "'", end: upTo("' to data type") },
	{ sign: "'", start: 'Truncated value: ', quote: "'", end: toLast("'") },
	// Oracle
	{ sign: '(', start: 'row with column values (', end: toLast(')') },
	// MongoDB
	{ sign: '{', start: 'dup key: {', end: toLast('}') },
	// what a library adds: Drizzle's and SQLAlchemy's parameters
	{ sign: '\n', start: '\nparams: ', end: (text) => text.length },
	{ sign: '\\', start: '\\nparams: ', end: (text) => text.length },
	{ sign: '[', start: '[parameters: ', end: toLast(']') },
	// Go, about an address it could not read
	{ sign: '"', start: 'invalid port ', quote: '"', end: upTo('" after host', '\\" after host') },
	{ sign: '"', start: 'invalid URL escape ', quote: '"', end: toLast('"') },
	// Postgres, a value that does not fit its format
	{ sign: '"', start: 'invalid value ', quote: '"', end: upTo('" for "', '\\" for \\"') },
	// Java's Postgres driver: a value of the wrong type, and the statement with a quote that never closes
	{ sign: ':', start: 'Bad value for type ', then: ' : ', end: toLineEnd },
	{ sign: ':', start: 'Bad value for type timestamp/date/time: ', end: toLineEnd },
	{
		sign: 'Q',
		start: ' started at position ',
		then: ' in SQL ',
		end: (_text, from, seek) => seek('. Expected ', from)
	},
	// Laravel writes the values in the statement with no quotes: the whole of it goes
	{ sign: '(', start: ' (Connection: ', then: ', SQL: ', end: toLastOfText },
	{ sign: '(', start: ' (SQL: ', end: toLastOfText },
	// more of Postgres
	missing('role'),
	missing('database'),
	missing('relation'),
	quoted('invalid value for parameter ', '"', ': '),
	quoted(' in tsquery: ', '"'),
	{
		sign: '"',
		start: 'time zone ',
		quote: '"',
		end: upTo('" not recognized', '\\" not recognized')
	},
	// more of SQLite
	{
		sign: '"',
		start: 'no such column: ',
		quote: '"',
		end: unless(NAME, upTo('" - should this be', '\\" - should this be'))
	},
	{ sign: ':', start: 'no such column: ', end: unlessNamed },
	quoted('bad JSON path: ', "'"),
	// more of MySQL
	quoted('XPATH syntax error: ', "'"),
	quoted(" can't be set to the value of ", "'"),
	{ sign: "'", start: 'Unknown column ', quote: "'", end: unless(NAME, upTo("' in '")) },
	{ sign: "'", start: 'Unknown database ', quote: "'", end: unless(NAME, toLast("'")) },
	// more of MongoDB
	{
		sign: "'",
		start: 'Failed to parse ',
		then: ' ',
		quote: "'",
		end: upTo("' in $convert")
	},
	{ sign: "'", start: 'Error parsing date string ', quote: "'", end: upTo("'; ") },
	quoted('unrecognized time zone identifier: ', '"'),
	{ sign: '{', start: ' with non-numeric argument: {', end: toLast('}') },
	{ sign: '{', start: ' of non-numeric type. {', end: upTo('} has the field ') },
	{ sign: '{', start: 'Cannot create field ', then: ' in element {', end: toLast('}') },
	{ sign: ':', start: 'unknown operator: ', end: unlessNamed },
	{ sign: '$', start: 'Unknown expression ', end: unlessNamed },
	quoted('no such command: ', "'"),
	// Redis, and its client for Python
	{ sign: "'", start: 'unknown command ', quote: "'", end: upTo("', with args beginning") },
	{ sign: '`', start: 'unknown command ', quote: '`', end: upTo('`, with args beginning') },
	quoted('with args beginning with: ', "'"),
	quoted('with args beginning with: ', '`'),
	{ sign: "'", start: 'unknown subcommand ', quote: "'", end: upTo("'. Try ") },
	quoted(' for CONFIG SET - ', "'"),
	{ sign: "'", start: 'Error in ACL SETUSER modifier ', quote: "'", end: upTo("': ") },
	quoted('user_script:', "'", ' near '),
	{ sign: '(', start: 'Command # ', then: ' (', end: upTo(') of pipeline caused error') },
	// Prisma: the object of the call, with the values in it, up to the blank line
	{
		sign: '{',
		start: '` invocation',
		then: '{\n',
		within: CODE,
		end: (_text, from, seek) => seek('\n\n', from)
	},
	{
		sign: '{',
		start: '` invocation',
		then: '{\\n',
		within: CODE,
		end: (_text, from, seek) => seek('\\n\\n', from)
	}
];
const SIGNS = [...new Set(SENTENCES.map(({ sign }) => sign))];

// Postgres's lines, with the two spaces only it writes, in the languages of the server Fita's customers use
const LINE =
	/(?:\n|\\n)(?:(?:DETAIL|DETALHE|DETALLE|CONTEXT|CONTEXTO|QUERY|CONSULTA|STATEMENT|COMANDO|SENTENCIA): {2}|(?:LINE|LINHA|L[IÍ]NEA) \d{1,9}: )/g;
// what may come after one: another of its lines, a library's, or the stack
const AFTER_LINE =
	/(?:\n|\\n)(?:[A-ZÇÃÉÍ]{4,12}(?: \d{1,9})?: |\[|\(|[ \t]+(?:at |\.\.\. )|Caused by: )/g;
const HIDDEN_ALREADY = /(?:\)=\(|contains \()\[redacted\]/;

function hideLines(text: string): string {
	const seek = seeker(text);
	let at = 0;
	return hide(text, (from) => {
		at = Math.max(at, from);
		for (let i = find(LINE, text, at); i < text.length; i = find(LINE, text, at)) {
			at = LINE.lastIndex;
			// the sentence stays when its value is already gone: it says the constraint's columns
			const line = text.slice(at, Math.min(lineEnd(at, seek), at + 2 * COLUMNS));
			if (HIDDEN_ALREADY.test(line) || line.startsWith(REDACTED)) continue;
			return [at, find(AFTER_LINE, text, at)];
		}
		return undefined;
	});
}

function hideSentence(
	text: string,
	{ start, then, within = BETWEEN, quote, end }: Sentence
): string {
	const seek = seeker(text);
	let at = 0;
	return hide(text, (from) => {
		at = Math.max(at, from);
		for (let i = text.indexOf(start, at); i >= 0; i = text.indexOf(start, at)) {
			at = i + start.length;
			let value = at;
			if (then) {
				value = seek(then, at) + then.length;
				if (value - at > within) continue;
			}
			if (quote) {
				while (text[value] === '\\') value++;
				if (text[value] !== quote) continue;
				value++;
			}
			const to = end(text, value, seek);
			if (to > value) return [value, to];
		}
		return undefined;
	});
}

// ----- the statement -----

// a space, or one written out, as in a `repr`
const _ = String.raw`(?:\s|\\[nrt])`;
const GAP = `${_}{1,20}`;
const MAYBE = `${_}{0,20}`;
// `"public"."full name"`, users, `shop`.`users`, [users]
const TABLE = String.raw`(?:"[^"\n]{1,100}"|\x60[^\x60\n]{1,100}\x60|\[[^\]\n]{1,100}\]|[^\s"\x60([]){1,300}`;
const ALIAS = String.raw`(?:${GAP}(?:as${GAP})?\w{1,60})?`;

/** The beginning of a statement. The first word is not enough: "select a plan" and "update the app" are not one. */
const STATEMENT = new RegExp(
	MAYBE +
		`(?:${[
			String.raw`(?:insert(?:${GAP}\w{1,20}){0,3}|replace)${GAP}into${GAP}${TABLE}${MAYBE}(?:\(|(?:as|values|select|with|default|set|overriding)\b)`,
			String.raw`merge${GAP}into${GAP}${TABLE}${ALIAS}${GAP}using\b`,
			String.raw`update${GAP}[^\n]{1,300}?${GAP}set${GAP}[^\s=]{1,300}${MAYBE}=`,
			String.raw`delete${GAP}from${GAP}${TABLE}${ALIAS}${GAP}(?:where|using|order|limit|returning)\b`,
			String.raw`with${GAP}(?:recursive${GAP})?${TABLE}${MAYBE}(?:\([^()]{1,1000}\)${MAYBE})?as${MAYBE}(?:(?:not${GAP})?materialized${MAYBE})?\(`,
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
const FROM = new RegExp(String.raw`${_}from${GAP}["\x60[(\\A-Za-z_\u0080-\uffff]`, 'gi');
const FIRST_WORD =
	/(?:insert|replace|merge|update|delete|with|call|create|alter|select)(?=\s|\\[nrt])/gi;

type IsStatement = (at: number, before?: number) => boolean;

/** Does a statement start at `at`? The table of a `select` comes `before` what follows the statement. */
function statements(text: string): IsStatement {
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
const IN_VALUE = /[A-Za-z0-9_\u0080-\uffff]/;
const ANY_IN_VALUE = new RegExp(IN_VALUE, 'g');
const VALUE_STOP = /['\\]/g;
const NUMBER = /\.?\d[\w.]*/y;
const EXPONENT = /[+-]\d+/y;
/** The pieces of a statement: what opens a value, a placeholder, a number, and the words, whose digits stay. */
const PIECE =
	/['"[\]]|\\[nrt]|\$(?:[A-Za-z_\u0080-\uffff][\w\u0080-\uffff]*)?\$|[$?:]\d+|#?\.?\d|[A-Za-z_$@#\u0080-\uffff][\w$@#\u0080-\uffff]*(?:\.\d\w*)?/g;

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

/** The end of a value between single quotes: `''` and `\'` are part of it. */
function valueEnd(text: string, from: number): number {
	let at = find(VALUE_STOP, text, from);
	while (at < text.length) {
		if (text[at] === '\\' || text[at + 1] === "'") at += 2;
		else if (closes(text, at)) return at;
		else at++;
		at = find(VALUE_STOP, text, at);
	}
	return text.length;
}

/** For a quote that never closes: the statement goes up to the last bracket, and what the database said stays. */
function lastBracket(text: string, from: number): number {
	// in a text that was cut, the bracket may be the value's
	if (text.endsWith('…')) return text.length;
	let at = text.lastIndexOf(']; ');
	if (at < from) at = text.lastIndexOf(']');
	const hidden = text.startsWith(REDACTED, from) && at === from + REDACTED.length - 1;
	return at < from || hidden ? text.length : at;
}

/** Where a value that never closes ends. */
type Unclosed = (from: number) => number;
/** Hides the values from `from` to `to`, or to the bracket that closes, and says where it stopped. */
type HideIn = (from: number, to: number, unclosed?: Unclosed, bracket?: boolean) => number;

/** The text with the values of its statements hidden, which `each` finds. */
function hideValues(text: string, each: (hideIn: HideIn) => void): string {
	let out = '';
	let done = 0;
	const cover = (from: number, to: number) => {
		out += text.slice(done, from) + REDACTED;
		done = to;
	};

	/** Hides the value of the quote at `open`, and says what comes after it. */
	const hideQuoted = (open: number, unclosed: Unclosed): number => {
		const from = open + 1;
		const single = text[open] === "'";
		let end = single
			? valueEnd(text, from)
			: text.indexOf(text[open - 1] === '\\' ? '\\"' : '"', from);
		if (end < 0) end = text.length;
		if (end === text.length) {
			// the quote that ends an `inspect`, with nothing after it
			if (find(ANY_IN_VALUE, text, from) === end) return end;
			end = unclosed(from);
		}
		if (end > from && (single || !isName(text, from, end))) cover(from, end);
		if (text.startsWith('\\"', end)) end++;
		return text[end] === text[open] ? end + 1 : end;
	};

	each((from, to, unclosed = () => text.length, bracket = false) => {
		let depth = 1;
		PIECE.lastIndex = from;
		for (let m = PIECE.exec(text); m && m.index < to; m = PIECE.exec(text)) {
			const piece = m[0];
			let at = m.index;
			let end = PIECE.lastIndex;
			if (piece === '[') depth++;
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
				end = numberEnd(text, at);
				cover(at, end);
			}
			PIECE.lastIndex = end;
		}
		return Math.max(to, done);
	});
	return done === 0 ? text : out + text.slice(done);
}

/** What comes before a statement, and what may come after it. */
const WRITTEN: readonly [start: string, ...ends: string[]][] = [
	['[SQL: ', ']\n', ']\\n'],
	['Failed query: ', '\nparams: ', '\\nparams: '],
	['### SQL: ', '\n###', '\\n###'],
	[':\n'],
	[':\\n']
];

/** The values in the statement a library wrote in the text, one kind of library at a time. */
function hideWritten(text: string, [start, ...ends]: (typeof WRITTEN)[number]): string {
	const seek = seeker(text);
	const isStatement = statements(text);
	return hideValues(text, (hideIn) => {
		for (let i = text.indexOf(start); i >= 0;) {
			let at = i + start.length;
			// after a colon, only when it is a statement, or what SQLite did not understand
			if (ends.length > 0 || isStatement(at) || text.endsWith('": syntax error', i))
				at = hideIn(at, Math.min(text.length, ...ends.map((mark) => seek(mark, at))));
			i = text.indexOf(start, at);
		}
	});
}

/** Spring's `SQL […]` and `bad SQL grammar […]`, and Hibernate's `[ERROR: …] [select …]`. */
function hideInBrackets(text: string): string {
	const isStatement = statements(text);
	return hideValues(text, (hideIn) => {
		for (let i = text.indexOf('['); i >= 0;) {
			let at = i + 1;
			const opens =
				text.endsWith('SQL grammar ', i) ||
				(text.endsWith('SQL ', i) && !text.endsWith('executing SQL ', i)) ||
				(text.endsWith('] ', i) && isStatement(at));
			if (opens) at = hideIn(at, text.length, (from) => lastBracket(text, from), true);
			i = text.indexOf('[', at);
		}
	});
}

const DASH = ' - ';
// the first line of the stack, or another one: what the driver said ends before it
const FRAME = /(?:\n|\\n)\s{1,20}at /g;
// a database that did not understand the statement repeats it from the word that is wrong
const NEAR = /(?= - )[^\n'"]{2,250} near \\?['"]([A-Za-z_]{0,100})/g;

/** knex's `insert into … values ('ana') - duplicate key …`, anywhere in the text. */
function hideBeforeDash(text: string): string {
	const isStatement = statements(text);
	const startsWord = (at: number) =>
		!IN_VALUE.test(text[at - 1] ?? '') || /\\[nrt]$/.test(text.slice(Math.max(0, at - 2), at));
	let near = find(NEAR, text, 0);
	let first = find(FIRST_WORD, text, 0);
	return hideValues(text, (hideIn) => {
		for (let at = 0; at < text.length;) {
			const end = find(FRAME, text, at);
			const next = Math.max(end, at) + 1;
			const dash = at + text.slice(at, end).lastIndexOf(DASH);
			if (dash < at) {
				at = next;
				continue;
			}
			if (near < at) near = find(NEAR, text, at);
			// with the database's word that it is a statement, its first word is enough, or the wrong one
			const isSure = near <= dash;
			let start = dash;
			if (isSure) {
				NEAR.lastIndex = near;
				const wrong = NEAR.exec(text)?.[1];
				const piece = text.slice(at, near);
				for (let i = wrong ? piece.indexOf(wrong) : -1; i >= 0; i = piece.indexOf(wrong!, i + 1))
					if (startsWord(at + i) && !IN_VALUE.test(piece[i + wrong!.length] ?? '')) {
						start = at + i;
						break;
					}
			}
			if (first < at) first = find(FIRST_WORD, text, at);
			for (; first < start; first = find(FIRST_WORD, text, first + 1))
				if (startsWord(first) && (isSure || isStatement(first, dash))) start = first;
			if (start === dash) at = next;
			else
				at = Math.max(
					next,
					hideIn(start, dash, (from) => (from <= dash ? dash : text.length))
				);
		}
	});
}

/** The values the app wrote by hand in the statement that a library repeats in its error. */
function hideStatements(text: string): string {
	let out = text;
	for (const written of WRITTEN) if (out.includes(written[0])) out = hideWritten(out, written);
	if (out.includes(DASH)) out = hideBeforeDash(out);
	return out.includes('[') ? hideInBrackets(out) : out;
}

/** The text without the passwords and the values a driver wrote in it. */
export function hideDriverText(text: string): string {
	let out = text;
	if (out.includes('://')) out = hidePasswords(out);
	out = hideStatements(out);
	// each sentence is only looked for in a text with its sign, which most don't have
	const signs = SIGNS.filter((sign) => out.includes(sign));
	if (signs.length > 0)
		for (const sentence of SENTENCES)
			if (signs.includes(sentence.sign) && out.includes(sentence.start))
				out = hideSentence(out, sentence);
	return /\n|\\n/.test(out) ? hideLines(out) : out;
}
