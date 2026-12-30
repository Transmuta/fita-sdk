/**
 * A document of MongoDB, or of another database like it, without the values in it: the names of the fields stay, with
 * the command and its collection. It is how a span's query (`query-text.ts`) and the log of MongoDB's own drivers
 * (`command-log.ts`) are read.
 */

import { WIDE } from './space.ts';
import { after, isName, numberEnd } from './statement.ts';

/** What goes out is at most this size, and what comes after it isn't read (MAX_STRING, in redact.ts). */
export const MAX_OUT: number = 32 * 1024;

export const WORD: RegExp = new RegExp(`[A-Za-z0-9_$@#${WIDE}]+`, 'y');
const VALUE = /[\s\u0085]*:[\s\u0085]*(["'])/y;
const FIELD = /[\s\u0085]*:/y;

/** A piece of the query: where it ends and, when it isn't to stay, what goes in its place. */
type Piece = [end: number, instead?: string];
export type Read = (text: string, at: number) => Piece;

/** The text with each piece as `read` says. */
export function rewrite(text: string, read: Read): string {
	let out = '';
	let done = 0;
	for (let at = 0; at < text.length && out.length + at - done <= MAX_OUT;) {
		const [end, instead] = read(text, at);
		if (instead !== undefined) {
			out += text.slice(done, at) + instead;
			done = end;
		}
		at = end;
	}
	return out + text.slice(done, done + MAX_OUT + 1);
}

/** The commands whose first field has the name of the collection: `{"find":"users"}`. */
const ON_COLLECTION = new Set(
	(
		'aggregate collmod collstats compact count create createindexes delete distinct drop dropindexes find ' +
		'findandmodify insert listindexes mapreduce reindex update validate'
	).split(' ')
);
/** The other commands of MongoDB, and the names its drivers give to an operation. */
const MONGO = new Set([
	...ON_COLLECTION,
	...(
		'aborttransaction authenticate buildinfo bulkwrite committransaction connectionstatus countdocuments createcollection ' +
		'createindex createuser currentop dbstats deletemany deleteone dropcollection dropdatabase dropindex endsessions ' +
		'estimateddocumentcount explain findone findoneanddelete findoneandreplace findoneandupdate getmore getparameter ' +
		'hello hostinfo insertmany insertone ismaster killcursors killop listcollections listdatabases ping remove ' +
		'renamecollection replaceone rungetmore runcommand save saslcontinue saslstart serverstatus startsession updatemany ' +
		'updateone usersinfo watch'
	).split(' ')
]);
export const isMongo = (word: string): boolean => MONGO.has(word.toLowerCase());

/** The field that ends at `end` is a command, and its value is the collection: where that value ends, or `end`. */
function collectionEnd(text: string, field: string, end: number): number {
	const from = after(VALUE, text, end);
	if (from === end || !ON_COLLECTION.has(field.toLowerCase())) return end;
	const close = text.indexOf(text[from - 1]!, from);
	return close > from && isName(text, from, close) ? close + 1 : end;
}

/** `operation` is what the span says it does, when it says it. */
export function document(mongodb: boolean, operation?: string): Read {
	let isFirst = mongodb;
	return (text, at) => {
		const c = text[at]!;
		if (c === '"' || c === "'") {
			let end = at + 1;
			while (end < text.length && text[end] !== c) end += text[end] === '\\' ? 2 : 1;
			if (end >= text.length) return [text.length, '"?"'];
			const isField = after(FIELD, text, end + 1) > end + 1 && isName(text, at + 1, end);
			const field = isField && isFirst ? text.slice(at + 1, end) : '';
			isFirst = false;
			if (!isField) return [end + 1, '"?"'];
			if (!field || (operation && operation !== field)) return [end + 1];
			// a command that isn't one is what somebody sent
			if (operation && !isMongo(field)) return [end + 1, '"?"'];
			return [collectionEnd(text, field, end + 1)];
		}
		const digit = c === '-' || c === '.' ? text[at + 1] : c;
		if (digit !== undefined && /\d/.test(digit))
			return [numberEnd(text, c === '-' ? at + 1 : at), '"?"'];
		if (!/[\s\u0085{[]/.test(c)) isFirst = false;
		return [Math.max(after(WORD, text, at), at + 1)];
	};
}
