/**
 * What Mongoose writes of each operation, with `debug` on: `Mongoose: people.insertOne({ name: 'ana' }, {})`. The
 * collection, the operation and the names of the fields stay, and each value becomes `?`. The arguments are what
 * `util.inspect` writes: one that can't be read to its end goes whole, with what comes after it.
 *
 * What says that it is this log is what Mongoose writes before it, an operation of a collection, and how an inspect
 * starts: `Mongoose: people.find(query) is slow` is the app's.
 */

import { hideDocument } from './command-log.ts';
import { MAX_OUT } from './document.ts';
import type { Edit } from './edits.ts';
import { REDACTED } from './redact-objects.ts';
import { SPACE, WIDE } from './space.ts';
import { after, isName } from './statement.ts';

/** The operations of a collection of MongoDB's driver, which are the ones Mongoose logs. */
const OPERATIONS =
	'aggregate|bulkWrite|count|countDocuments|createIndex|createIndexes|createSearchIndex|createSearchIndexes|' +
	'deleteMany|deleteOne|distinct|drop|dropIndex|dropIndexes|dropSearchIndex|estimatedDocumentCount|find|findOne|' +
	'findOneAndDelete|findOneAndReplace|findOneAndUpdate|indexes|indexExists|indexInformation|' +
	'initializeOrderedBulkOp|initializeUnorderedBulkOp|insert|insertMany|insertOne|isCapped|listIndexes|' +
	'listSearchIndexes|options|remove|rename|replaceOne|update|updateMany|updateOne|updateSearchIndex|watch';
const OPERATION = new RegExp(`^(?:${OPERATIONS})$`);

/** The colour of a terminal, as in `space.ts`, and also in a text inside another, with more backslashes. */
const COLOUR = String.raw`(?:${String.fromCharCode(27)}|\\{1,20}(?:u001b|x1b|e|033))\[[\d;]{0,20}m`;
/** Mongoose colours its name, and writes when it was before it when asked to. */
const LEAD = new RegExp(
	String.raw`(?:^|\W|\dm)Mongoose:(?: |${COLOUR}){1,4}(?:[^\s(]{1,255}\.(?:${OPERATIONS})\((?=(?:${COLOUR}){0,2}(?:\)|\\*["'\x60]|[{[<\d-]|(?:new )?[A-Z]\w{0,99}[ (]|(?:null|undefined|true|false)(?:[,)]|${COLOUR})))|[^\n(]{1,255}\.(?:${OPERATIONS})\((?=[{[]))`,
	'g'
);

/** The arguments of the operations in the text, without their values. */
export function mongooseEdits(text: string): Edit[] {
	const edits: Edit[] = [];
	if (!text.includes('Mongoose:')) return edits;
	LEAD.lastIndex = 0;
	while (LEAD.test(text)) {
		const from = LEAD.lastIndex;
		const args = readArguments(text, from);
		if (!args) {
			// where the values end, nobody knows
			edits.push({ from, to: text.length, instead: REDACTED });
			break;
		}
		edits.push({ from, to: args.end, instead: args.hidden, isWhole: true });
		LEAD.lastIndex = args.end;
	}
	return edits;
}

const BLANK = new RegExp(`(?:${SPACE}|${COLOUR}|[\\n\\r]|\\\\{1,20}[nrt])+`, 'y');
/** `name:`, and the name of a field in quotes is read with the texts. */
const KEY = new RegExp(`[A-Za-z_$${WIDE}][\\w$${WIDE}]*(?=:)`, 'y');
/** What an inspect writes with no quotes and is not a value, or is one with nothing in it. */
const WORD =
	/(?:(?:new )?[A-Z]\w{0,99}(?=[ ]?[({])|(?:null|undefined|true|false|NaN|Infinity)(?!\w)|\[(?:Object|Array|Circular \*\d{1,9}|redacted|Object: null prototype)\]|<ref \*\d{1,9}>|=>|\.\.\. \d{1,18} more (?:item|character|entr)\w{1,3}|[,?]|\ufdd0+)/y;
/** What it writes with no quotes and is one. */
const VALUE = new RegExp(
	String.raw`(?:\d{4,6}-\d\d-\d\dT[\d:.]{1,20}Z|-?(?:Infinity|\d[\w.]{0,400}(?:[+-]\d{1,5})?)|<Buffer[^>\n]*>|\[(?:Function|class|Symbol)[^\]\n]{0,300}\])(?=[\s,)\]}]|${COLOUR}|$)`,
	'y'
);
const REGEX_FLAGS = new RegExp(String.raw`[dgimsuvy]{0,8}(?=\s?[,)\]}]|${COLOUR})`, 'y');
const COLOURS = new RegExp(`(?:${COLOUR})*`, 'y');
const MARK = /\\*["'`]/y;
const CLOSES: Record<string, string> = { '{': '}', '[': ']', '(': ')' };

/** After the `quote` that closes what is open since `from`, with `bars` backslashes before it, or -1. */
function closeOf(text: string, from: number, quote: string, bars: number): number {
	for (let i = text.indexOf(quote, from); i >= 0; i = text.indexOf(quote, i + 1)) {
		let start = i;
		while (start > from && text[start - 1] === '\\') start--;
		if (i - start === bars) return i + 1;
		// with more of them, how many are the value's depends on how many texts this one is inside of
		if (i - start !== 2 * bars + 1) return -1;
	}
	return -1;
}

/** The arguments from `start` to the bracket that closes them. Nothing, when one of them can't be read. */
function readArguments(text: string, start: number): { hidden: string; end: number } | undefined {
	const open = [')'];
	let out = '';
	for (let at = start; at < text.length;) {
		const c = text[at]!;
		const kept = Math.max(after(BLANK, text, at), after(KEY, text, at), after(WORD, text, at));
		if (kept > at) {
			out += text.slice(at, kept);
			at = kept;
			continue;
		}
		const close = CLOSES[c];
		let end = after(VALUE, text, at);
		if (end > at) out += '?';
		else if (close) {
			open.push(close);
			out += c;
			end = at + 1;
		} else if (c === open.at(-1)) {
			if (open.length === 1) return { hidden: out, end: at };
			open.pop();
			out += c;
			end = at + 1;
		} else if (c === ':') {
			out += c;
			end = at + 1;
		} else if (c === '/') {
			const closed = closeOf(text, at + 1, '/', 0);
			REGEX_FLAGS.lastIndex = closed;
			if (closed < 0 || !REGEX_FLAGS.test(text)) return undefined;
			end = REGEX_FLAGS.lastIndex;
			out += '?';
		} else {
			const from = after(MARK, text, at);
			if (from === at) return undefined;
			end = closeOf(text, from, text[from - 1]!, from - 1 - at);
			if (end < 0) return undefined;
			const isField =
				text[after(COLOURS, text, end)] === ':' && isName(text, from, end - (from - at));
			out += isField ? text.slice(at, end) : '?';
		}
		at = end;
	}
	return undefined;
}

// ----- the same as fields, when `debug` is a function that gives them to the app's logger -----

const COLLECTIONS = /^coll(?:ection)?(?:name)?$/i;
const METHODS = /^method(?:name)?$/i;
const ARGUMENTS = new Set(
	(
		'args arguments methodargs params query filter conditions criteria update doc docs document documents ' +
		'pipeline options opts projection'
	).split(' ')
);

/** Does the object say which collection and which of its operations? */
export function isOperation(fields: Record<string, unknown>, names: string[]): boolean {
	const has = (list: RegExp, isOne: (value: string) => boolean) =>
		names.some((name) => {
			const value = list.test(name) ? fields[name] : undefined;
			return typeof value === 'string' && isOne(value);
		});
	return (
		has(METHODS, (value) => OPERATION.test(value)) && has(COLLECTIONS, (value) => value !== '')
	);
}

export const isArgument = (name: string): boolean => ARGUMENTS.has(name.toLowerCase());

/** An argument the app turned into text, as a JSON or an inspect. */
export function hideArgument(text: string): string {
	const json = text.length <= MAX_OUT ? hideDocument(text) : undefined;
	if (json !== undefined) return json;
	const args = readArguments(`${text})`, 0);
	return args?.end === text.length ? args.hidden : REDACTED;
}

/** Does it have names or items of its own to go through? An id, a date and a session are one value. */
export function hasFields(value: object): boolean {
	if (Array.isArray(value) || value instanceof Map || value instanceof Set) return true;
	const type = Object.getPrototypeOf(value) as object | null;
	return type === null || Object.getPrototypeOf(type) === null;
}

/** The name of a field of a document, or `?` when it doesn't look like one: an app may use a value as a name. */
export const fieldName = (name: string): string => (isName(name, 0, name.length) ? name : '?');
