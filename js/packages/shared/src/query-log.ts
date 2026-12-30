/**
 * The queries an ORM logs, without the values in them (contract/driver_text.json, `query_logs`): the query stays, and
 * its parameters, written after it, go, with the values the app wrote by hand.
 *
 * What says that a text is one of them is its shape: what the ORM writes before the query, or a whole statement at the
 * beginning of the text or of a line. `User Load balancer (2ms)` and `args=(1, 2)` are the app's own words.
 */

import { closing, endOfGroup, REDACTED } from './redact-objects.ts';
import { COLOUR } from './space.ts';
import {
	ALIAS,
	DELETE,
	REPLACE,
	UPDATE,
	after,
	find,
	FIRST_WORD,
	GAP,
	hideValues,
	lastIn,
	MAYBE,
	PLACEHOLDER,
	SAID,
	seeker,
	statements,
	TABLE
} from './statement.ts';

// Rails, GORM and TypeORM put them in the middle of the query
const COLOR = new RegExp(COLOUR, 'gi');

/** `select` in any case, in an expression that sees the case. */
const anyCase = (word: string) => word.replace(/[a-z]/g, (c) => `[${c.toUpperCase()}${c}]`);

/** What comes before a query, and nothing else. */
const CERTAIN = [
	// Ecto: `QUERY OK source="users" db=0.5ms idle=12.3ms`, and the query in the next line
	String.raw`QUERY (?:OK|ERROR)(?=[^\n]{0,300} db=\d)[^\n]{0,500}?(?:\n|\\n| (?=(?:${['select', 'insert', 'update', 'delete', 'with'].map(anyCase).join('|')})[\s\u0085]))`,
	// GORM
	String.raw`\[\d{1,9}(?:\.\d{1,9})?ms\] \[rows:-?\d{0,18}\] `,
	// Prisma, and TypeORM's debug
	String.raw`prisma:query `,
	String.raw`typeorm:query:(?:log|error|slow) `,
	// EF Core
	String.raw`CommandTimeout='\d{1,9}'\][\s\u0085]{0,4}`,
	// knex's debug
	String.raw`__knexQueryUid\\?["']?: ?\\?["'][\w-]{1,50}\\?["'],[\s\u0085]{0,20}\\?["']?sql\\?["']?: ?\\?["'\x60]`
];
/** Sequelize, which writes the parameters after the query with nothing around them: `…; "ana", 41`. */
const SEQUELIZE = String.raw`Execut(?:ing|ed) \((?:default|[0-9a-f-]{36})\): `;
/** SQLite did not understand the statement, which comes in the next line, or in GRDB's error between backticks. */
const SQLITE = String.raw`": syntax error(?:\n|\\n)|\bwhile executing \x60`;
/** Django: `(0.001) SELECT …; args=('ana',); alias=default`. */
const DJANGO = String.raw`\(\d{1,9}\.\d{3}\) `;
/** What an app may write too: only before a statement. */
const MAYBE_QUERY = [
	// Rails: `User Load (0.5ms)  SELECT …`
	String.raw`\(\d{1,9}(?:\.\d{1,9})?ms\)[\s\u0085]{1,4}`,
	// TypeORM and Drizzle
	String.raw`\b[Qq]uery(?: failed| is slow)?: `,
	// SQLite, with the statement in the next line
	String.raw`\bno such (?:function|table|column|module): [^\n\\]{1,300}(?:\n|\\n)`,
	// Hibernate
	String.raw`Hibernate: `,
	String.raw`\[Hibernate\] `,
	String.raw`\bSlow query took \d{1,18} milliseconds \[`,
	// Hibernate 5
	String.raw`\bSlowQuery: \d{1,18} milliseconds\. SQL: '`
];
/** Any of them, in groups: what is certain, Sequelize, SQLite and Django. */
const LEAD = new RegExp(
	`(${CERTAIN.join('|')})|(${SEQUELIZE})|(${SQLITE})|(${DJANGO})|${MAYBE_QUERY.join('|')}`,
	'g'
);
/** Any of the words a query starts with, for a log that is known to be of one. */
const VERB =
	/[\s\u0085]*(?:select|insert|replace|merge|update|delete|with|call|do|create|alter|drop|set|show|explain|pragma|truncate|values|exec|execute|begin)\b/iy;
const BLANKS = /[\s\u0085]{0,20}/y;

const WRITTEN_WORD = /[\s\u0085]{0,20}([a-z]{5,7})[\s\u0085]/iy;
const MISSPELT = ['select', 'insert', 'update', 'delete'];
/** One letter away from them too, and words of an app: `elect`, `invert 5 images`, `updated 5 users`. */
const WORDS = /^(?:elect|invert|inset|(?:select|insert|update|delete)[sdr])$/;

/** Is `word` the other with one letter missing, added or changed, or with two neighbours swapped? */
function isNear(word: string, other: string): boolean {
	if (word === other || Math.abs(word.length - other.length) > 1) return false;
	let i = 0;
	while (i < word.length && word[i] === other[i]) i++;
	if (word.length < other.length) return word.slice(i) === other.slice(i + 1);
	if (word.length > other.length) return word.slice(i + 1) === other.slice(i);
	const isSwapped = word[i] === other[i + 1] && word[i + 1] === other[i];
	return (
		word.slice(i + 1) === other.slice(i + 1) ||
		(isSwapped && word.slice(i + 2) === other.slice(i + 2))
	);
}

/** `selct 'ana'`: a database repeats it, and the ORM logs it, only where something else says that it is a query. */
function isMisspelt(text: string, at: number): boolean {
	WRITTEN_WORD.lastIndex = at;
	const word = WRITTEN_WORD.exec(text)?.[1]?.toLowerCase();
	return word !== undefined && !WORDS.test(word) && MISSPELT.some((other) => isNear(word, other));
}

/** Where the query was called from, in the next line: `↳ app/models/user.rb:12`. And the stack. */
const CALLER = /(?:\n|\\n)(?:[\s\u0085]{0,20}↳|[\s\u0085]{1,20}at )/g;
/** Sequelize's parameters. */
const AFTER_QUERY = /; (?=\\*"|[\d{[-]|(?:null|true|false)\b)/g;
/** Django's. */
const ARGS = /; args=(?=[[({])/g;
/** SQLAlchemy's, in a log of their own: `[generated in 0.00012s] ('ana', 41)`. */
const ENGINE =
	/\[(?:generated in|cached since|insertmanyvalues|no key|caching disabled|raw sql|dialect [^\s\u0085]{1,100} does not support caching)(?: [^\]\n]{1,200})?\] (?=[[({])/g;
/** The same with the logger's name to say it: an older SQLAlchemy's parameters, and the rows it read. */
const ROW = /[\s\u0085]*(?:Row )?(?=[[({])/y;
/** Only that, from the start to the end: `[app] (0.001) SELECT …` is not. */
const IN_ROW = String.raw`[\s\u0085]*(?:["'\d[({<-]|\w+\(|None|True|False|nil|null|true|false)[^]*`;
const WHOLE_ROW = new RegExp(
	String.raw`^[\s\u0085]*(?:Row )?(?:\(${IN_ROW}\)|\[${IN_ROW}\]|\{${IN_ROW}\})[\s\u0085]*$`
);
/** The same length, without the brackets of what is already hidden, which open and close nothing. */
const withoutHidden = (text: string): string =>
	text.replaceAll(REDACTED, 'x'.repeat(REDACTED.length));
/** The database's name, which ends the line in the newer ones, and may be written in a value of the older ones. */
const ALIAS_END = /^; alias=[^\s\u0085'"()[\]{},;]+[\s\u0085]*$/;
const CLOSER: Record<string, string> = { '[': ']', '(': ')', '{': '}' };

/** `left join b on`. */
const JOINED = `(?:(?:left|right|full|inner|outer|cross|natural)${GAP}){0,3}join${GAP}${TABLE}${ALIAS}${GAP}(?:on|using)\\b`;
const CONDITION = String.raw`where${GAP}[^\n]{0,300}?(?:[=<>]|\bin${MAYBE}\(|\bi?like\b|\bbetween\b|\bis${GAP}(?:not${GAP})?null\b)`;
/** What follows the table of a `select`, in a statement and not in a sentence ("select a plan from the list"). */
const AFTER_TABLE = new RegExp(
	`${GAP}from${GAP}${TABLE}${ALIAS}(?:,${MAYBE}\\(${MAYBE}values${MAYBE}\\(|${GAP}(?:${[
		CONDITION,
		JOINED,
		`(?:order|group)${GAP}by\\b`,
		String.raw`(?:limit|offset)${GAP}[\d$?:@]`
	].join('|')}))`,
	'iy'
);
/** The other statements, when nothing else says that the text is one. */
const WHOLE = new RegExp(
	`(?:${[
		String.raw`(?:insert(?:${GAP}\w{1,20}){0,3}|${REPLACE})${GAP}into${GAP}${TABLE}(?:${GAP}as${GAP}[\w"]{1,60})?${MAYBE}(?:\([^()]{1,2000}\)${MAYBE})?(?:values|select|default|overriding|set)\b`,
		String.raw`${UPDATE}${TABLE}${ALIAS}(?:${GAP}${JOINED}[^\n]{1,300}?)?${GAP}set${GAP}[^\s\u0085=]{1,300}${MAYBE}=`,
		`${DELETE}${TABLE}${ALIAS}${GAP}(?:${CONDITION}|using\\b)`,
		`merge${GAP}into${GAP}${TABLE}${ALIAS}${GAP}using(?:${MAYBE}\\(${MAYBE}(?:select|values|with)\\b|${GAP}${TABLE}${ALIAS}${GAP}on\\b[^\\n]{1,300}?=)`,
		`with${GAP}(?:recursive${GAP})?${TABLE}${MAYBE}(?:\\([^()]{1,1000}\\)${MAYBE})?as${MAYBE}(?:(?:not${GAP})?materialized${MAYBE})?\\(${MAYBE}(?:select|insert|update|delete|values)\\b`,
		String.raw`do${GAP}(?:cast|convert|sleep|get_lock|release_lock|json_\w{1,30})\(`
	].join('|')})`,
	'iy'
);
const FROM = new RegExp(`${GAP}from${GAP}`, 'gi');
/** What may be before a whole statement: the beginning, a line, or what a logger writes (`DEBUG: `, `[db] `). */
const BEFORE = /(?:^|\n|\\n|[:\])>|]|\*\/)[\s\u0085]{0,4}$/;
/** The same, and what a program writes between two errors, or before one that is in a list, an object or brackets. */
const JOINED_BY = /(?:^|\n|\\n|[:\])>|;,([]|\*\/|["'`]|[\s\u0085]-|caused by)[\s\u0085]{0,4}$/i;

const REPEATED = /(?:\[SQL|### SQL|Failed query): $/;

/** The start of a whole statement from `at` on, with nothing before it that says so. */
function wholeStatement(text: string, at = 0, before = BEFORE): number {
	let from = -1;
	for (let i = find(FIRST_WORD, text, at); i < text.length; i = find(FIRST_WORD, text, i + 1)) {
		// a library's error, whose statement ends where it says
		if (REPEATED.test(text.slice(Math.max(0, i - 16), i))) continue;
		if (!before.test(text.slice(Math.max(0, i - 14), i))) continue;
		if (after(WHOLE, text, i) > i) return i;
		if (!/^select/i.test(text.slice(i, i + 6))) continue;
		if (from < i) from = find(FROM, text, i);
		if (after(AFTER_TABLE, text, from) > from) return i;
	}
	return text.length;
}

/** ` - ` and what a driver says, and not the rest of a subtraction (`a - b and`). */
const BY_DASH =
	/ - (?![\w."$?:]+[\s\u0085]*(?:$|[,)=<>;+*/|-]|(?:and|or|from|as|then|where|order|group|limit)\b))(?=[A-Za-z])/gi;

/** Finds what comes after the comments at a place: Rails and sqlcommenter write some before the statement. */
const comments = (text: string) => {
	const seek = seeker(text);
	return (at: number): number => {
		for (
			let open = after(BLANKS, text, at);
			text.startsWith('/*', open);
			open = after(BLANKS, text, at)
		) {
			const end = seek('*/', open + 2);
			if (end === text.length) break;
			at = end + 2;
		}
		return at;
	};
};

/** What closes the group that opens at `open`: the last one of the line, since a value has them too. */
function lastCloser(text: string, open: number, to: number): number {
	const at = lastIn(text, CLOSER[text[open]!]!, open + 1, to);
	return at < 0 ? to : at;
}
const lineOf = (text: string, at: number): number => {
	const end = text.indexOf('\n', at);
	return end < 0 ? text.length : end;
};

/** Is the text one that is worth reading? It has the word of a statement, or of what an ORM writes around one. */
const MAY_BE =
	/select|insert|update|delete|replace|merge|with[\s\u0085]|cast\(|call[\s\u0085]|do[\s\u0085]|create[\s\u0085]|alter[\s\u0085]|\] [[({]|\[rows:|execut|syntax error|args=|query|hibernate|\dms\)|\.\d{3}\) /i;

/** Where a log of a query starts: at what the ORM writes before the query, or before its parameters (SQLAlchemy). */
type Lead = { index: number; end: number; found: RegExpExecArray; isEngine: boolean };

/** The first lead from `at` on, which only goes forward. One with no query after it, where an app may write it, isn't one. */
function leads(text: string, isQuery: boolean): (at: number) => Lead | undefined {
	const isStatement = statements(text);
	const pastComments = comments(text);
	const seek = seeker(text);
	const startsQuery = (found: RegExpExecArray, end: number): boolean => {
		if (REPEATED.test(text.slice(Math.max(0, end - 16), end))) return false;
		const [, certain, sequelize, sqlite, django] = found;
		if (certain) return true;
		const start = pastComments(end);
		return (
			isStatement(start) ||
			isMisspelt(text, start) ||
			(django !== undefined && seek('; alias=', start) < text.length) ||
			((isQuery || !!sequelize || !!sqlite || (!!django && seek('; args=', start) < text.length)) &&
				after(VERB, text, start) > start)
		);
	};
	const search = (pattern: RegExp, isEngine: boolean) => {
		let last: Lead | undefined;
		let isOver = false;
		return (at: number): Lead | undefined => {
			if (last && last.index >= at) return last;
			last = undefined;
			pattern.lastIndex = at;
			while (!isOver && !last) {
				const found = pattern.exec(text);
				if (!found) isOver = true;
				else if (isEngine || startsQuery(found, pattern.lastIndex))
					last = { index: found.index, end: pattern.lastIndex, found, isEngine };
			}
			return last;
		};
	};
	const query = search(LEAD, false);
	const engine = search(ENGINE, true);
	return (at) => {
		const [a, b] = [query(at), engine(at)];
		return a && b ? (a.index < b.index ? a : b) : (a ?? b);
	};
}

/**
 * Tells, of a text, whether a sentence of a driver starts from `from` on and before `to`, where a query would start. That
 * query may be in the value the sentence repeats, which whoever fills in a form chooses, so the sentence is read first.
 */
export type AfterSentence = (text: string) => (from: number, to: number) => boolean;

/**
 * The log of a query without its values. `isQuery` is when the logger's name says it is one. With
 * `sentences`, it stops at the first query that comes after one. With `onlyLeads`, a statement with nothing before it
 * that says it is a log is not read.
 */
export function hideQueryLog(
	text: string,
	isQuery: boolean,
	mysql: boolean,
	gorm = false,
	sentences?: AfterSentence,
	onlyLeads = false
): string {
	if (!isQuery && !MAY_BE.test(text)) return text;
	const plain = /\[[\d;]{0,20}m/.test(text) ? text.replace(COLOR, '') : text;
	let found = false;

	const out = hideValues(
		plain,
		(hideIn, cover) => {
			const next = leads(plain, isQuery);
			const isAfter = sentences?.(plain);
			const seek = seeker(plain);
			/**
			 * The query that starts at `from`, up to where it was called from, and the `parameters` after it. What looks like
			 * any of them inside a value isn't one. `isBare` is when nothing before the query says that it is one: what comes
			 * after it may be what the driver says. `isFirst` is
			 * when it is before any lead: it ends at the next one.
			 */
			const hideQuery = (
				from: number,
				parameters?: RegExp,
				isBare = false,
				texts = gorm,
				isFirst = false
			): number => {
				found = true;
				for (let at = from; ;) {
					const caller = seek(CALLER, at);
					const opens = parameters ? seek(parameters, at) : plain.length;
					const to = Math.min(
						caller,
						opens,
						isBare ? Math.min(seek(BY_DASH, at), seek(SAID, at)) : caller,
						(isFirst && next(at)?.index) || plain.length
					);
					at = hideIn(at, to, { log: true, texts, start: from });
					if (at > to) continue;
					if (to === plain.length || to !== opens) return to;
					const open = after(parameters!, plain, opens);
					const end = parameters === ARGS ? lineOf(plain, open) : plain.length;
					if (parameters === AFTER_QUERY) cover(open, end);
					else {
						const alias = lastIn(plain, '; alias=', open, end);
						const isAlias = alias > open && ALIAS_END.test(plain.slice(alias, end));
						cover(open + 1, lastCloser(plain, open, isAlias ? alias : end));
					}
					return end;
				}
			};

			let at = 0;
			// what comes first is what the text is: a lead further on may be in a value, which anybody writes
			const first = next(0)?.index ?? plain.length;
			const start = isQuery ? comments(plain)(0) : 0;
			if (onlyLeads) at = 0;
			else if (
				isQuery &&
				first > 0 &&
				(after(VERB, plain, start) > start || isMisspelt(plain, start))
			)
				at = hideQuery(0, undefined, false, gorm, true);
			else {
				const whole = wholeStatement(plain);
				if (whole < first && !isAfter?.(0, whole))
					at = hideQuery(whole, undefined, true, gorm, true);
			}
			for (let lead = next(at); lead; lead = next(at)) {
				if (isAfter?.(at, lead.index)) return;
				if (lead.isEngine) {
					found = true;
					at = lastCloser(plain, lead.end, lineOf(plain, lead.end));
					cover(lead.end + 1, at);
					continue;
				}
				const [text, , sequelize, , django] = lead.found;
				at = hideQuery(
					lead.end,
					sequelize ? AFTER_QUERY : django ? ARGS : undefined,
					false,
					gorm || text.includes('[rows:')
				);
			}
		},
		mysql
	);
	return found || (isQuery && out !== plain) ? out : text;
}

/**
 * The values of every whole statement of the text, and not only of the first one: errors come one inside another, and a
 * log may have many. Each ends where the driver says something, at the start of a log, or at the quote it is between.
 * `isJoined` says that the text has something of a database's already: only then does a ` - ` or a `; ` start another one,
 * as in an app's own `job 7 - insert …` it does not.
 */
export function hideEachStatement(
	text: string,
	mysql: boolean,
	gorm = false,
	isJoined = true
): string {
	const before = isJoined ? JOINED_BY : BEFORE;
	if (!MAY_BE.test(text)) return text;
	return hideValues(
		text,
		(hideIn) => {
			const seek = seeker(text);
			const next = leads(text, false);
			let at = wholeStatement(text, 0, before);
			while (at < text.length) {
				const mark = /\\*["'`]$/.exec(text.slice(Math.max(0, at - 12), at))?.[0] ?? '';
				const past = mark ? closing(text, at, mark) : -1;
				const quote = past < 0 ? text.length : past - mark.length;
				let end = at;
				let to: number;
				do {
					const lead = next(end)?.index ?? text.length;
					to = Math.min(quote, lead, seek(CALLER, end), seek(BY_DASH, end), seek(SAID, end));
					if (to < end) break;
					end = hideIn(end, to, { log: true, texts: gorm, start: at });
				} while (end > to);
				at = wholeStatement(text, Math.max(to, at + 1), before);
			}
		},
		mysql
	);
}

/** Where the bracket that opens the text of a query's logger is, and what closes it, when no lead comes before it. */
function opening(text: string, isWhole: boolean): [number, number] | undefined {
	const plain = withoutHidden(text);
	const row = after(ROW, plain, 0);
	if (!/[[({]/.test(plain[row] ?? '') || (isWhole && !WHOLE_ROW.test(plain))) return undefined;
	const lead = leads(text, true)(0);
	if (lead && (!isWhole || lead.index <= row)) return undefined;
	return [row + 1, lastCloser(plain, row, text.length)];
}

/** A text that is only a row, or the parameters alone: `('ana', 41)`. Nothing, when it is not. */
export function hideRow(text: string): string | undefined {
	const row = opening(text, true);
	return row && text.slice(0, row[0]) + REDACTED + text.slice(row[1]);
}

/**
 * What the text of a query's logger has between the brackets it starts with: `[db] select …`. It goes after everything
 * else, or a statement and a driver's sentence that come later in the text would lose what says what they are.
 */
export function hideOpening(text: string): string {
	const row = opening(text, false);
	return row ? text.slice(0, row[0]) + REDACTED + text.slice(row[1]) : text;
}

/** The loggers that only write queries, or where the queries go, by how their name starts. */
const LOGGERS = [
	'django.db.backends',
	'sqlalchemy.engine',
	'org.hibernate.sql',
	'org.hibernate.sql_slow',
	'org.hibernate.type',
	'org.hibernate.orm.jdbc',
	'microsoft.entityframeworkcore.database.command',
	'activerecord',
	'ecto',
	'gorm',
	'prisma',
	'typeorm',
	'sequelize',
	'knex',
	'drizzle',
	'doctrine'
];

/** Is this the name of the logger of an ORM's queries? */
export function isQueryLogger(name: unknown): boolean {
	if (typeof name !== 'string') return false;
	const n = name.toLowerCase();
	return LOGGERS.some(
		(l) => n.startsWith(l) && (n.length === l.length || '.:'.includes(n[l.length]!))
	);
}

const BINDS = new Set([
	'params',
	'parameters',
	'binds',
	'bind',
	'bindings',
	'args',
	'values',
	'replacements',
	// the row, in what Sequelize gives its logger
	'instance'
]);
const QUERIES = ['sql', 'query', 'statement', 'raw'];

/** Is the field the one with a query's parameters? */
export const isBind = (name: string): boolean => BINDS.has(name.toLowerCase());
/** Is the field the one with the query? */
export const isQueryField = (name: string): boolean => QUERIES.includes(name.toLowerCase());

/** The piece of a query alone (`where`, in what Sequelize gives its logger), without its values. */
export const hidePiece = (text: string): string =>
	hideValues(text, (hideIn) => void hideIn(0, text.length));

/**
 * Does the object have a query, with its parameters beside it? knex, Prisma's event, TypeORM's error, Laravel.
 * Sequelize's second argument has them alone, and is known by its two flags.
 */
export function hasQuery(object: Record<string, unknown>, names: string[]): boolean {
	if (typeof object['plain'] === 'boolean' && typeof object['raw'] === 'boolean') return true;
	return names.some((name) => {
		if (!QUERIES.includes(name.toLowerCase())) return false;
		const text = object[name];
		if (typeof text !== 'string') return false;
		const start = comments(text)(0);
		return statements(text)(start) || (isGorm(object) && isMisspelt(text, start));
	});
}

/** What GORM gives a structured logger: `{ duration: '0.387ms', rows: 2, sql: '…' }`. */
export const isGorm = (object: Record<string, unknown>): boolean =>
	typeof object['sql'] === 'string' && 'rows' in object && 'duration' in object;

/** Is the item's message a query that waits for its parameters? Laravel's `select … where "email" = ?`. */
export function waitsForParameters(message: unknown): boolean {
	return (
		typeof message === 'string' &&
		find(PLACEHOLDER, message, 0) < message.length &&
		statements(message)(comments(message)(0))
	);
}

/** The fields with the parameters of the query in the message: numbered, or a list. */
export const isListed = (name: string, value: unknown): boolean =>
	/^\d{1,9}$/.test(name) ||
	(/^context$/i.test(name) &&
		value !== null &&
		typeof value === 'object' &&
		(Array.isArray(value) || Object.keys(value).every((key) => /^\d{1,9}$/.test(key))));

// a field with a query or with its parameters, in an object turned into text: `"sql":"`, `{ params: [`
const QUERY_FIELD = new RegExp(
	String.raw`(^|[\s\u0085,{([])(\\*["'])?(?:(${QUERIES.join('|')})|(${[...BINDS].join('|')}))(\\*["'])?[\s\u0085]{0,4}(?:=>|:)[\s\u0085]{0,20}(\\*["'\x60]|[[{]|-?\d[\w.]*)`,
	'gi'
);

/**
 * An object with a query, turned into text: `{"query":"select … = ?","bindings":["ana"],"time":0.5}`. The query stays
 * without its values, and the parameters go. With no statement in it, the text is the app's.
 */
export function hideQueryFields(text: string, mysql: boolean, sentences?: AfterSentence): string {
	if (!/sql|query|statement|raw/i.test(text) || !/[{[]/.test(text)) return text;
	// knex's, which has a rule of its own
	if (text.includes('__knexQueryUid')) return text;
	const isStatement = statements(text);
	/** The field at `m`: whether it has a query, and where its value is. */
	const read = (m: RegExpExecArray) => {
		const [, , open = '', query, , close = '', value = ''] = m;
		const start = QUERY_FIELD.lastIndex;
		if (open !== close || text.startsWith(REDACTED, start - 1)) return undefined;
		const isQuoted = /["'`]$/.test(value);
		if (query && !(isQuoted && isStatement(start))) return undefined;
		let end = start;
		if (isQuoted) {
			const past = closing(text, start, value);
			end = past < 0 ? text.length : past - value.length;
		} else if (/^[[{]/.test(value)) {
			const past = endOfGroup(text, start - 1);
			end = /[\]}]/.test(text[past - 1]!) ? past - 1 : past;
		}
		const from = /^-?\d/.test(value) ? start - value.length : start;
		return { isQuery: query !== undefined, from, end };
	};
	const isAfter = sentences?.(text);
	const fields: NonNullable<ReturnType<typeof read>>[] = [];
	QUERY_FIELD.lastIndex = 0;
	for (let m = QUERY_FIELD.exec(text); m; m = QUERY_FIELD.exec(text)) {
		const field = read(m);
		if (!field) continue;
		if (field.isQuery && isAfter?.(fields.at(-1)?.end ?? 0, m.index)) break;
		fields.push(field);
		QUERY_FIELD.lastIndex = Math.max(field.end, QUERY_FIELD.lastIndex);
	}
	if (!fields.some((field) => field.isQuery)) return text;
	let out = '';
	let done = 0;
	for (const { isQuery, from, end } of fields) {
		// each one on its own: a quote that never closes would be looked for in the rest of the text, for each of them
		const value = text.slice(from, end);
		const hidden = isQuery
			? hideValues(value, (hideIn) => void hideIn(0, value.length), mysql)
			: value.trim() && REDACTED;
		out += text.slice(done, from) + (hidden || value);
		done = end;
	}
	return out + text.slice(done);
}
