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

import { commandEdits, elixirEdits } from './command-log.ts';
import { blankHidden, hideAny, keepBoth } from './edits.ts';
import { mongooseEdits } from './mongoose-log.ts';
import {
	type AfterSentence,
	hideOpening,
	hideQueryFields,
	hideEachStatement,
	hideQueryLog,
	hideRow
} from './query-log.ts';
import { endOfValue, REDACTED } from './redact-objects.ts';
import {
	after,
	closes,
	find,
	blankWords,
	FIRST_WORD,
	hideValues,
	IN_VALUE,
	lastIn,
	NAME,
	SAID,
	seeker,
	SHORT,
	statements,
	type Seek
} from './statement.ts';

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

// ----- the address -----

// what ends an address in a text
const OUTSIDE = /[\s\u0085"'`<>]/g;
const USER_END = /[\s\u0085"'`<>/?#@:]/g;
const HOST_END = /[\s\u0085"'`<>/?#@]/g;
const PORT = /\d*(?=$|[/?#,;)\]}\s\u0085"'`<>])/y;

// a password with a space in it, which only a wrong address has: up to the `@`, near and on the same line
const WITH_SPACES = /[^\n"'`<>@]{1,100}@/y;

/** `scheme://user:password@host`: the password, which may have `/`, `:` and `@` in it when the app didn't encode it. */
export function hidePasswords(text: string): string {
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
	const at = lastIn(text, mark, from, lineEnd(from, seek));
	return at < 0 ? text.length : at;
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

/** The value goes up to the last `mark` of the text. */
const toLastOf =
	(mark: string): End =>
	(text, from) => {
		const at = text.lastIndexOf(mark);
		return at >= from ? at : text.length;
	};
const toLastOfText = toLastOf(')');
const toLastBracket = toLastOf(']');

/** The same, where the value is written with its line breaks as `\n`, and only a real one ends the line. */
const toLastWritten =
	(mark: string): End =>
	(text, from, seek) => {
		const at = lastIn(text, mark, from, seek('\n', from));
		return at < 0 ? text.length : at;
	};

const NOT_ADDRESS = ' does not appear to be an IPv4 or IPv6 ';
/** The value goes up to the last ` (` of the line, which says what is wrong with it, and may repeat the value. */
const toReason: End = (text, from, seek) => {
	const at = lastIn(text, NOT_ADDRESS, from, seek('\n', from));
	return at < 0 ? toLastWritten(' (')(text, from, seek) : at;
};

/**
 * The last end mark of the line, because a value may have one, or the first one further on. With none the text was cut,
 * and it goes to the end, unless EF Core hid the values itself: `@p='?'`.
 */
const toCommandType: End = (text, from, seek) => {
	const mark = "], CommandType='";
	const next = seek(mark, from);
	if (next < text.length) return Math.max(next, lastIn(text, mark, from, seek('\n', from)));
	return after(NO_VALUES, text, from) > from ? -1 : text.length;
};
const NO_VALUES = /(?:@?\w{1,100}='\?'(?: \([^()]{0,100}\))*(?:, )?){1,300}\]/y;

const FORMATS = [' into binary format for ', ' into text format for '];
/** The value goes up to the last ` into text format for ` of the line. */
const toFormat: End = (text, from, seek) => {
	const end = seek('\n', from);
	const first = Math.min(...FORMATS.map((mark) => seek(mark, from)));
	if (first >= end) return -1;
	return Math.max(...FORMATS.map((mark) => lastIn(text, mark, from, end)));
};

const toSort: End = (_text, from, seek) =>
	Math.min(seek('\nSort: ', from), seek('\\nSort: ', from), seek(' planner returned error', from));

/** The bracket right before what only knex writes next. */
const toKnexUid: End = (text, from, seek) => {
	const uid = seek('__knexQueryUid', from);
	// with none between the two, looking back for each one would read the text again
	return uid < text.length && seek(']', from) < uid ? text.lastIndexOf(']', uid) : -1;
};

const keyEnd = upTo(
	') already exists',
	') is not present in',
	') is still referenced',
	') conflicts with'
);
const ROW_END = /\)\.?(?=$|[\n"'\\\]])/g;
// the quote that closes a piece of the query: the value can have quotes of its own
const NEAR_END = /"(?=$|[\s\u0085\\),.:;'\]}])/g;
const WORD = /^(?:[A-Za-z_]+|[^\w'"]+)$/;
const NAME_RUN = /[\w.$ -]*/y;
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
	{ sign: '[', start: '[parameters: ', end: toLastWritten(']') },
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
	// a number that does not fit, with the expression around it, in MySQL
	quoted(' value is out of range in ', "'"),
	// what Postgres says of a JSON, without the label of its line
	{ sign: '"', start: 'Token ', quote: '"', end: upTo('" is invalid', '\\" is invalid') },
	...[
		'end of input',
		'array element or "]"',
		'"," or "]"',
		'":"',
		'JSON value',
		'string',
		'string or "}"',
		'"," or "}"'
	].map((what) => quoted(`Expected ${what}, but found `, '"')),
	{ sign: ':', start: 'JSON data, line ', then: ': ', end: toLineEnd },
	// asyncpg, which cuts the value: `$1: 'ana' ('str' object cannot be interpreted as an integer)`
	{ sign: '(', start: 'invalid input for query argument $', then: ': ', end: toReason },
	// pgx, which writes any value of Go there
	{ sign: '(', start: 'unable to encode ', end: toFormat },
	quoted('invalid UUID ', "'"),
	quoted('invalid UUID ', '"'),
	// a piece of the statement, in a database that says nothing after it
	{
		sign: '"',
		start: 'near ',
		quote: '"',
		end(_text, from, seek) {
			const to = seek(NEAR_END, from);
			return seek("'", from) < to ? to : -1;
		}
	},
	// MongoDB, the query it could not run
	{ sign: ':', start: 'error processing query: ', then: 'Tree: ', within: CODE, end: toSort },
	// Hibernate's parameters, and what it read
	{ sign: '[', start: 'binding parameter ', then: '- [', end: toLastBracket },
	{ sign: '[', start: 'extracted value ', then: '-> [', end: toLastBracket },
	{ sign: '[', start: 'extracted value ', then: '- [', end: toLastBracket },
	// EF Core's
	{ sign: '[', start: '[Parameters=[', end: toCommandType },
	// TypeORM's and Drizzle's, when the query is in a text of its own
	{ sign: '[', start: '-- PARAMETERS: [', end: toLast(']') },
	{ sign: '[', start: '-- params: [', end: toLast(']') },
	// knex's
	{ sign: '[', start: 'bindings: [', end: toKnexUid },
	{ sign: '[', start: 'bindings":[', end: toKnexUid },
	{ sign: '[', start: 'bindings\\":[', end: toKnexUid },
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
	/(?:\n|\\n)(?:(?:DETAIL|DETALHE|DETALLE|CONTEXT|CONTEXTO|QUERY|CONSULTA|STATEMENT|COMANDO|SENTENCIA): {2}|(?:LINE|LINHA|L[IÍ]NEA) (?:\d{1,9}|\[redacted\]): )/g;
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

// what MongoDB puts in `errInfo` when a document does not pass the collection's validation
const CONSIDERED =
	/(?:failingDocumentId|consideredValues?)(?:\\*["'])?[\s\u0085]{0,20}(?:=>|[:=])[\s\u0085]{0,20}/g;

function hideConsidered(text: string, rest: number): string {
	return hide(text, (from) => {
		for (;;) {
			CONSIDERED.lastIndex = from;
			if (!CONSIDERED.test(text) || CONSIDERED.lastIndex > text.length - rest) return undefined;
			const start = CONSIDERED.lastIndex;
			const end = endOfValue(text, start);
			if (end > start) return [start, end];
			from = start;
		}
	});
}

const QUOTED = /(^|[^\w])b?(['"])/g;

/** Python's `'ana' does not appear to be an IPv4 or IPv6 interface`, where the value comes before the sentence. */
function hideNotAddress(text: string, rest: number): string {
	let at = 0;
	return hide(text, (from) => {
		for (let i = text.indexOf(NOT_ADDRESS, at); i >= 0; i = text.indexOf(NOT_ADDRESS, at)) {
			const line = Math.max(from, at, lastIn(text, '\n', at, i) + 1);
			at = i + NOT_ADDRESS.length;
			// asyncpg's, whose sentence has the value twice
			if (text.slice(line, i).includes('invalid input for query argument $')) continue;
			let start = i;
			while (start > line && /\d/.test(text[start - 1]!)) start--;
			if (start < i) return [start, i];
			// the first quote of the line that opens a value: this one may have others inside
			// only up to the sentence, so that the text is not read to its end for each one
			const base = Math.max(0, line - 1);
			for (const m of text.slice(base, i).matchAll(QUOTED)) {
				start = base + m.index + m[0].length;
				if (rest > 0 && start > text.length - rest) break;
				if (m[2] === text[i - 1] && start < i - 1) return [start, i - 1];
			}
		}
		return undefined;
	});
}

function hideSentence(
	text: string,
	{ start, then, within = BETWEEN, quote, end }: Sentence,
	limit = text.length
): string {
	const seek = seeker(text);
	let at = 0;
	return hide(text, (from) => {
		at = Math.max(at, from);
		for (let i = text.indexOf(start, at); i >= 0 && i < limit; i = text.indexOf(start, at)) {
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

// ----- the statement a library repeats -----

/** What comes before a statement, and what may come after it. */
const WRITTEN: readonly [start: string, ...ends: string[]][] = [
	['[SQL: ', ']\n', ']\\n'],
	['Failed query: ', '\nparams: ', '\\nparams: '],
	['### SQL: ', '\n###', '\\n###'],
	[':\n'],
	[':\\n']
];

/** The values in the statement a library wrote in the text, one kind of library at a time. */
function hideWritten(
	text: string,
	[start, ...ends]: (typeof WRITTEN)[number],
	mysql: boolean,
	sentences?: AfterSentence
): string {
	const seek = seeker(text);
	const isStatement = statements(text);
	const isAfter = sentences?.(text);
	return hideValues(
		text,
		(hideIn) => {
			let last = 0;
			for (let i = text.indexOf(start); i >= 0;) {
				if (isAfter?.(last, i)) return;
				let at = i + start.length;
				// after a colon, only when it is a statement, or what SQLite did not understand
				if (ends.length > 0 || isStatement(at) || text.endsWith('": syntax error', i))
					at = hideIn(at, Math.min(text.length, ...ends.map((mark) => seek(mark, at))));
				last = at;
				i = text.indexOf(start, at);
			}
		},
		mysql
	);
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

/** Spring's `SQL […]` and `bad SQL grammar […]`, and Hibernate's `[ERROR: …] [select …]`. */
function hideInBrackets(text: string, mysql: boolean, sentences?: AfterSentence): string {
	const isStatement = statements(text);
	const isAfter = sentences?.(text);
	return hideValues(
		text,
		(hideIn) => {
			let last = 0;
			for (let i = text.indexOf('['); i >= 0;) {
				let at = i + 1;
				const opens =
					text.endsWith('SQL grammar ', i) ||
					(text.endsWith('SQL ', i) && !text.endsWith('executing SQL ', i)) ||
					(text.endsWith('] ', i) && isStatement(at));
				if (opens) {
					if (isAfter?.(last, i)) return;
					at = last = hideIn(at, text.length, {
						unclosed: (from) => lastBracket(text, from),
						bracket: true
					});
				}
				i = text.indexOf('[', at);
			}
		},
		mysql
	);
}

const DASH = ' - ';
// the first line of the stack, or another one: what the driver said ends before it
const FRAME = /(?:\n|\\n)[\s\u0085]{1,20}at /g;
// a database that did not understand the statement repeats it from the word that is wrong
const NEAR =
	/(?= - |: (?:Error \d|ERROR|pq: |near ))[^\n'"]{1,250} near \\?['"]([A-Za-z_]{0,100})/g;

/**
 * knex's `insert into … values ('ana') - duplicate key …`, anywhere in the text, and the same with a colon in the
 * place of the dash when what comes after it is a database's error.
 */
function hideBeforeError(
	text: string,
	mysql: boolean,
	sentences?: AfterSentence,
	toLast = false
): string {
	const isAfter = sentences?.(text);
	const isStatement = statements(text);
	const startsWord = (at: number) =>
		!IN_VALUE.test(text[at - 1] ?? '') || /\\[nrt]$/.test(text.slice(Math.max(0, at - 2), at));
	/** Where `word` is, whole, between `from` and `to`. */
	const wordIn = (word: string, from: number, to: number): number => {
		const piece = text.slice(from, to);
		for (let i = word ? piece.indexOf(word) : -1; i >= 0; i = piece.indexOf(word, i + 1))
			if (startsWord(from + i) && !IN_VALUE.test(piece[i + word.length] ?? '')) return from + i;
		return to;
	};
	let near = find(NEAR, text, 0);
	let said = find(SAID, text, 0);
	let first = find(FIRST_WORD, text, 0);
	const hideBefore = (hideIn: Parameters<Parameters<typeof hideValues>[1]>[0]) => {
		for (let at = 0; at < text.length;) {
			const end = find(FRAME, text, at);
			const next = Math.max(end, at) + 1;
			const dash = at + text.slice(at, end).lastIndexOf(DASH);
			let colon = -1;
			for (; said < end; said = find(SAID, text, said + 1)) if (said >= at) colon = said;
			const last = Math.max(dash, colon);
			if (last < at) {
				at = next;
				continue;
			}
			if (near < at) near = find(NEAR, text, at);
			// with the database's word that it is a statement, its first word is enough, or the wrong one
			let start = last;
			let isSure = false;
			if (near <= last) {
				NEAR.lastIndex = near;
				start = wordIn(NEAR.exec(text)?.[1] ?? '', at, near);
				if (start === near) start = last;
				isSure = text.startsWith(DASH, near);
			}
			if (first < at) first = find(FIRST_WORD, text, at);
			for (; first < start; first = find(FIRST_WORD, text, first + 1))
				if (startsWord(first) && (isSure || isStatement(first, last))) start = first;
			const stop = toLast || colon <= start ? last : colon;
			if (start < stop && isAfter?.(at, start)) return;
			if (start >= stop) at = next;
			else
				at = Math.max(
					next,
					hideIn(start, stop, { unclosed: (from) => (from <= stop ? stop : text.length) })
				);
		}
	};
	return hideValues(text, hideBefore, mysql);
}

/** The values the app wrote by hand in the statement that a library repeats in its error. */
function hideStatements(text: string, mysql: boolean, sentences?: AfterSentence): string {
	let out = text;
	for (const written of WRITTEN)
		if (out.includes(written[0])) out = hideWritten(out, written, mysql, sentences);
	if (out.includes(DASH) || (out.includes(': ') && SAID_IN.test(out)))
		out = hideBeforeError(out, mysql, sentences);
	return out.includes('[') ? hideInBrackets(out, mysql, sentences) : out;
}
const SAID_IN = new RegExp(SAID.source);

/** The text says that the database is MySQL or MariaDB, where what is between double quotes is a text. */
const MYSQL =
	/error in your SQL syntax|my_?sql|mariadb|\berror \d{4} \(\w{5}\)|\bSQLSTATE\[\w{5}\]: [^\n:]{1,100}: [1-9]\d{3} |\bSQLSTATE\[42S\d\d\]|\bER_[A-Z]{2,30}_|\bUnknown column '|\bDuplicate entry '/i;

/** What else is known of a text besides what is written in it. */
export type Known = {
	/** The error is MySQL's or MariaDB's: its driver's class, or its number with its state. */
	mysql?: boolean;
	/** The logger is the one of an ORM's queries. */
	query?: boolean;
	/** It is an argument of an operation of MongoDB: its names stay, and no value does. */
	argument?: boolean;
	/** What GORM logs: the values it writes are between double quotes, where its names are not. */
	gorm?: boolean;
};

/** The text without the passwords and the values a driver wrote in it. */
export function hideDriverText(text: string, known: Known = {}): string {
	const safe = text.includes('://') ? hidePasswords(text) : text;
	return keepBoth(safe, elixirEdits, (it, isElixir) =>
		keepBoth(it, commandEdits, (rest, isCommand) =>
			keepBoth(rest, mongooseEdits, (last, isMongoose) =>
				hideStatementsAndSentences(last, known, isElixir || isCommand || isMongoose)
			)
		)
	);
}

function hideStatementsAndSentences(text: string, known: Known, hasLog: boolean): string {
	if (!known.query) return hideKnown(text, known, hasLog);
	// a text that is only a row goes first: a value in it could be taken for the start of a query
	return hideRow(text) ?? hideOpening(hideKnown(text, known, hasLog));
}

/**
 * What comes first is what the text is, and the rules read it in that order. But where a statement ends is not always
 * certain: a value may have a quote nobody escaped, or a database's error in it, and a text may be many logs, one after
 * the other. So each rule also reads, alone, the text as it came, and what any of the readings hides is hidden.
 */
function hideKnown(text: string, known: Known, hasLog: boolean): string {
	const inOrder = hideInOrder(text, known);
	// most texts have neither a value nor a statement, and are read once
	if (inOrder === text && find(FIRST_WORD, text, 0) === text.length) return text;
	return hideAny(text, (it) => {
		const mysql = isMysql(it, known);
		const isQuery = known.query === true;
		const isJoined = hasLog || inOrder !== text;
		const sentences = hideSentences(it);
		const readings: [string, string][] = [
			[it, it === text ? inOrder : hideInOrder(it, known)],
			[it, hideStatements(it, mysql)],
			[it, hideBeforeError(it, mysql, undefined, true)],
			[it, sentences],
			[it, hideQueryLog(it, isQuery, mysql, known.gorm, undefined, true)],
			[it, hideEachStatement(it, mysql, known.gorm, isJoined)]
		];
		// as though the statements with more words before the table weren't any: what follows them may be read otherwise
		const plainer = blankWords(it);
		if (plainer !== it) readings.push([plainer, hideInOrder(plainer, known)]);
		// a value in a sentence may have `params: [` in it, which takes what is after it, a query with values too
		const told = blankHidden(it, sentences);
		if (told !== it) readings.push([told, hideInOrder(told, known)]);
		// in standard SQL a backslash escapes nothing: the quote after it closes the value
		const standard = it.replace(/\\(?=')/g, 'x');
		if (standard !== it) {
			readings.push(
				[standard, hideInOrder(standard, known)],
				[standard, hideStatements(standard, mysql)],
				[standard, hideBeforeError(standard, mysql, undefined, true)],
				[standard, hideEachStatement(standard, mysql, known.gorm, isJoined)]
			);
			const both = blankWords(standard);
			if (both !== standard) readings.push([both, hideInOrder(both, known)]);
		}
		return readings;
	});
}

const isMysql = (text: string, known: Known): boolean =>
	known.mysql || (MYSQL.test(text) && !/\[Microsoft\]|\bORA-\d/.test(text));

function hideInOrder(text: string, known: Known): string {
	if (!known.query) return hideOnce(text, known);
	// knowing the logger never hides less: its rules read what is left of the text after all the others
	return hideOnce(hideOnce(text, { ...known, query: false }), known);
}

function hideOnce(text: string, known: Known): string {
	let out = text;
	const mysql = isMysql(text, known);
	const hideQueries = (sentences?: AfterSentence): void => {
		// before anything reads the statement in it as one of a sentence
		out = hideQueryFields(out, mysql, sentences);
		out = hideStatements(out, mysql, sentences);
		out = hideQueryLog(out, known.query === true, mysql, known.gorm, sentences);
	};
	// What comes first is what the text is: a query in the value of a sentence isn't one, nor a sentence in the value of
	// a query. So a query after a sentence waits for the sentences before it.
	let rest = 0;
	hideQueries((of) => {
		// most texts have no query, and don't need them looked for
		let next: ReturnType<typeof sentencesOf> | undefined;
		return (from, to) => {
			next ??= sentencesOf(of);
			const isAfter = next(from) < to;
			if (isAfter) rest = Math.max(rest, of.length - to);
			return isAfter;
		};
	});
	if (rest > 0) {
		out = hideSentences(out, rest);
		hideQueries();
	}
	out = hideSentences(out);
	return /\n|\\n/.test(out) ? hideLines(out) : out;
}

const STARTS = [
	...new Set([...SENTENCES.map(({ start }) => start), 'failingDocumentId', 'consideredValue'])
];

/** Where the next sentence starts, from a place on, which only goes forward. */
function sentencesOf(text: string): (at: number) => number {
	const seek = seeker(text);
	const starts = STARTS.filter((start) => text.includes(start));
	// Python's, whose value comes before it: from the start of its line
	const address = text.indexOf(NOT_ADDRESS);
	const line = address < 0 ? text.length : text.lastIndexOf('\n', address) + 1;
	let next = -1;
	return (at) => {
		if (next < at)
			next = Math.min(line < at ? text.length : line, ...starts.map((start) => seek(start, at)));
		return next;
	};
}

/** The sentences with which a driver repeats a value: the ones that start before the last `rest` characters. */
function hideSentences(text: string, rest = 0): string {
	let out = text;
	if (/failingDocumentId|consideredValue/.test(out)) out = hideConsidered(out, rest);
	if (out.includes(NOT_ADDRESS)) out = hideNotAddress(out, rest);
	// each sentence is only looked for in a text with its sign, which most don't have
	const signs = SIGNS.filter((sign) => out.includes(sign));
	if (signs.length > 0)
		for (const sentence of SENTENCES)
			if (signs.includes(sentence.sign) && out.includes(sentence.start))
				out = hideSentence(out, sentence, out.length - rest);
	return out;
}
