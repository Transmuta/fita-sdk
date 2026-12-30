/**
 * What MongoDB's own drivers log of each command, with their log at debug (contract/command_log.json): the whole of it
 * in `command`, and what came back in `reply`, each a document in JSON. The command and the names of the fields stay,
 * as in a span's query, and each value becomes `?`. The driver cuts a long one, and nothing there says where a value
 * ends: a document that is not whole goes whole.
 *
 * The names come from MongoDB's specification, which every driver follows. An app also has a `command` of its own:
 * what says that it is this log is `commandName` beside a `requestId` that is a number.
 */

import { document, MAX_OUT, rewrite } from './document.ts';
import type { Edit } from './edits.ts';
import { closing, endOfGroup, REDACTED } from './redact-objects.ts';

/** The document without its values; nothing, when it is not whole. */
export function hideDocument(text: string, command?: string): string | undefined {
	try {
		JSON.parse(text);
	} catch {
		return undefined;
	}
	const out = rewrite(text, document(true, command));
	// what comes after that size was not read
	return out.length > MAX_OUT ? undefined : out;
}

/** What the fields of the log have: the command's name, or nothing when it is another log. */
export function commandOf(fields: Record<string, unknown>, names: string[]): string | undefined {
	const value = (name: string) => {
		const own = names.find((n) => n.toLowerCase() === name);
		return own === undefined ? undefined : fields[own];
	};
	const command = value('commandname');
	return typeof command === 'string' && /^-?\d+$/.test(String(value('requestid')))
		? command
		: undefined;
}

/** Is the field the one with a document? .NET writes it with a capital. */
export const isDocumentField = (name: string): boolean => /^(?:command|reply)$/i.test(name);

/** What goes out of that field. The event the app listens to has the document as an object, which goes whole. */
export function hideDocumentField(value: unknown, command: string): string {
	return (
		(typeof value === 'string' && value.length <= MAX_OUT
			? hideDocument(value, command)
			: undefined) ?? REDACTED
	);
}

// what is between a name and its value: `command: '{`, `command{`, and `\\\"command\\\":\\\"{`, some levels down
const BETWEEN = String.raw`[ :=>"'\x60\\\]]`;
// a number, and not an id that starts with one
const REQUEST = new RegExp(String.raw`requestid(?:${BETWEEN}{1,40}-?\d{1,20}(?![\w-])|-?\d)`, 'i');
/** What comes right before a document. */
const LEADS = {
	// `command: '{…`, `"reply":"{\"…`, `command{…`, and `Command reply: {…`
	field: `(?:command|reply)${BETWEEN}{0,40}`,
	// .NET, the values alone: `… Command started insert shop {…`, and with how long it took
	dotnet: String.raw`Command (?:started|succeeded) [^\s{]{1,300} [^\s{]{1,300} (?:[\d.,E+-]{1,30} )?\\{0,20}["']?`,
	// Ruby: `localhost:27017 req:7 conn:1:1 sconn:9 | shop.insert | STARTED | {"insert"=>…`
	ruby: String.raw` \| STARTED \| `
};
/** The spec's sentence, which is Java's: `Command "insert" started on … The request ID is 7 and … Command: {…`. */
const SENTENCE = /The request ?ID is -?\d/;
const DOTNET = new RegExp(LEADS.dotnet);
const RUBY = /\breq:\d{1,20} [^|\n]{0,300}\|[^|\n]{0,300} \| STARTED \| /;
/** Elixir's driver has a log of its own: `CMD insert "people" [documents: […]] db=0.4ms`. */
const ELIXIR =
	/(?:^|[\s\u0085"']|\[\d{1,3}m)CMD [A-Za-z]{1,40} (?:\\{0,20}"[^"\n]{0,300}"|-|\d{1,20}) (?=\[)/;
const ELIXIR_END = / db=\d[\d.e+-]*ms/g;

/** The documents of the command in the text, without their values. */
export function commandEdits(text: string): Edit[] {
	if (!text.includes('{') || !/command|STARTED/i.test(text)) return [];
	const leads: string[] = [];
	if ((/commandname/i.test(text) && REQUEST.test(text)) || SENTENCE.test(text))
		leads.push(LEADS.field);
	if (DOTNET.test(text)) leads.push(LEADS.dotnet);
	if (RUBY.test(text)) leads.push(LEADS.ruby);
	return leads.length > 0
		? documentEdits(text, new RegExp(`(?:${leads.join('|')})(?=\\{)`, 'gi'))
		: [];
}

function documentEdits(text: string, lead: RegExp): Edit[] {
	const edits: Edit[] = [];
	for (let m = lead.exec(text); m; m = lead.exec(text)) {
		const from = lead.lastIndex;
		const mark = /\\*["'`]$/.exec(m[0])?.[0] ?? '';
		const to = mark ? closing(text, from, mark) - mark.length : endOfDocument(text, from);
		const instead = to > from ? hideEscaped(text.slice(from, to), mark.slice(-1)) : undefined;
		if (instead === undefined) {
			// where the values end, nobody knows
			edits.push({ from: from - mark.length, to: text.length, instead: REDACTED });
			break;
		}
		edits.push({ from, to, instead, isWhole: true });
		lead.lastIndex = to;
	}
	return edits;
}

/** Where the document that opens at `at`, with no quotes around it, ends, or the end of the text. */
function endOfDocument(text: string, at: number): number {
	if (IS_ESCAPED.test(text.slice(at, at + 20))) return endOfGroup(text, at);
	let depth = 0;
	let isText = false;
	for (let i = at; i < text.length; i++) {
		const c = text[i];
		if (c === '"') isText = !isText;
		else if (isText) i += c === '\\' ? 1 : 0;
		else if (c === '{') depth++;
		else if (c === '}' && --depth === 0) return i + 1;
	}
	return text.length;
}

// `{\"insert\"…`: whatever is around the document, its own quotes have backslashes
const IS_ESCAPED = /^\{\s*\\/;
/** How many texts there may be one inside the other: a line of JSON in a field of another. */
const MAX_LEVELS = 4;
const ESCAPED = /\\(?:u([0-9a-fA-F]{4})|x([0-9a-fA-F]{2})|([\s\S]))/g;
const LETTERS: Record<string, string> = { n: '\n', r: '\r', t: '\t', b: '\b', f: '\f' };

const unescape = (text: string): string =>
	text.replace(ESCAPED, (_, u: string | undefined, x: string | undefined, c: string) =>
		u || x ? String.fromCharCode(parseInt((u ?? x)!, 16)) : (LETTERS[c] ?? c)
	);

/** The document as it is in a text inside another, with the backslashes of each: it goes out the same way. */
function hideEscaped(written: string, quote: string): string | undefined {
	const mark = IS_ESCAPED.test(written) ? '"' : quote;
	let text = written;
	for (let level = 0; level <= MAX_LEVELS; level++) {
		let hidden = hideDocument(text);
		if (hidden !== undefined) {
			for (; level > 0; level--)
				hidden = hidden.replace(/[\\"'`]/g, (c) => (c === '\\' || c === mark ? `\\${c}` : c));
			return hidden;
		}
		if (!text.includes('\\')) return undefined;
		text = unescape(text);
	}
	return undefined;
}

/** The arguments of the command that Elixir's driver logs. */
export function elixirEdits(text: string): Edit[] {
	const lead = text.includes('CMD ') && ELIXIR.exec(text);
	if (!lead) return [];
	const from = lead.index + lead[0].length;
	let to = text.length;
	ELIXIR_END.lastIndex = from;
	for (let m = ELIXIR_END.exec(text); m; m = ELIXIR_END.exec(text)) to = m.index;
	return [{ from, to, instead: REDACTED }];
}
