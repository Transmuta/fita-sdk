/**
 * An object the app turned into text before sending it (a `JSON.stringify` in the message, an `inspect`, a dump
 * written by another language): the field name is right there, in the middle of the text, and the value is hidden by
 * the same rule as the fields. What counts as a field and what is prose, and where each value ends, belongs to
 * `contract/redact.json`, in `objects_about`.
 *
 * The text comes from outside: every search here only moves forward, and the cost is linear in its size.
 */

import { SPACE } from './space.ts';

export const REDACTED = '[redacted]';

// A name, what closes it (the quote, with the backslashes of a JSON inside another, or the `]` of PHP's `[name] =>`),
// the separator and the spaces after it. `Token::create` is a code name, and `token == x`, a comparison. The
// character before is part of the expression, with no lookbehind: in an old Safari that is a syntax error and would
// take down the whole bundle.
const FIELD = new RegExp(
	String.raw`(^|[^\w-])([\w-]+)(\\*["']|\])?${SPACE}*(=>|:|=(?!>))(?![:=])(${SPACE}*)`,
	'g'
);
const OPENED = new RegExp(`[{[(,]${SPACE}?$`);
const MARK = /\\*["']/y;
// backslashes with no quote go all at once: one by one, each would read the remaining ones again
const TOKEN = /\\+["']?|["'{}[\]]/g;

// where a bare value ends: that of `[name] =>`, that of a quoted name or one glued to its colon, and the others
const LINE = /[^\r\n]*/y;
const WORD = /[^,}\] \r\n]*/y;
const PHRASE = /[^,}\])\r\n]*/y;

/**
 * Where the quoted text that starts at `from` closes: the same quote, with the same backslashes before it. -1 if it
 * doesn't.
 */
export function closing(text: string, from: number, mark: string): number {
	for (let i = from; (i = text.indexOf(mark.slice(-1), i)) >= 0; from = ++i) {
		let bars = i;
		while (bars > from && text[bars - 1] === '\\') bars--;
		if (i - bars === mark.length - 1) return i + 1;
	}
	return -1;
}

/**
 * Where the list or object that opens at `start` closes, not counting what is inside quotes; or the end of the text.
 */
export function endOfGroup(text: string, start: number): number {
	let depth = 0;
	TOKEN.lastIndex = start;
	for (let m = TOKEN.exec(text); m; m = TOKEN.exec(text)) {
		const last = m[0].slice(-1);
		if (last === '"' || last === "'") {
			const end = closing(text, TOKEN.lastIndex, m[0]);
			if (end < 0) break;
			TOKEN.lastIndex = end;
		} else if (last === '{' || last === '[') depth++;
		else if (last !== '\\' && --depth === 0) return TOKEN.lastIndex;
	}
	return text.length;
}

/** Where the bare value that starts at `start` ends: trailing spaces are not part of it. */
function endOfBare(text: string, start: number, value: RegExp): number {
	value.lastIndex = start;
	value.test(text);
	let end = value.lastIndex;
	while (end > start && text[end - 1] === ' ') end--;
	return end;
}

const NUMBER = /^-?\d+(?:\.\d+)?$/;

/**
 * What a value written with no quotes is: `true` and `false` (`True`, in Python), a number, or the text itself. What
 * comes after it in a sentence or closes the object (`500,`, `500}`) is not part of it.
 */
export function bareValue(text: string): unknown {
	let end = text.length;
	while (end > 0 && ',;)}]'.includes(text[end - 1]!)) end--;
	const value = text.slice(0, end);
	if (/^(?:true|false)$/i.test(value)) return /^t/i.test(value);
	return NUMBER.test(value) ? Number(value) : text;
}

/** What goes in the place of a value, instead of the mark. */
export type Cover = (value: string) => string;

/** The text without the value of the fields whose name is secret. */
export function hideFields(
	text: string,
	isSecretName: (name: string, value?: unknown) => boolean,
	cover?: Cover
): string {
	let out = '';
	let from = 0;
	FIELD.lastIndex = 0;
	for (let m = FIELD.exec(text); m; m = FIELD.exec(text)) {
		const [, before = '', name = '', close, separator, blanks = ''] = m;
		const start = FIELD.lastIndex;
		// what comes after the name may be another name
		FIELD.lastIndex = m.index + before.length + name.length;
		const listed = close === ']';
		if (close && before !== (listed ? '[' : close.slice(-1))) continue;
		if (start === text.length || (listed && separator !== '=>')) continue;
		MARK.lastIndex = start;
		const mark = MARK.exec(text)?.[0];
		// `name:value` is how Go writes a map and a struct; `name://`, an address
		const glued = separator === ':' && blanks[0] !== ' ' && !text.startsWith('//', start);
		const isField =
			close ||
			mark ||
			glued ||
			// after the object opens, or after a comma, with or without a space in between
			OPENED.test(text.slice(Math.max(0, m.index - 1), m.index + 1));
		// the name last: it is the most expensive check
		if (!isField || !isSecretName(name)) continue;

		let end: number;
		let hidden = REDACTED;
		if (mark) {
			end = closing(text, start + mark.length, mark);
			// without the closing quote, the text was cut in the middle of the value
			hidden = mark + REDACTED + (end < 0 ? '' : mark);
			if (end < 0) end = text.length;
		} else if (text[start] === '{' || text[start] === '[') end = endOfGroup(text, start);
		else {
			end = endOfBare(text, start, listed ? LINE : close || glued ? WORD : PHRASE);
			if (!isSecretName(name, bareValue(text.slice(start, end)))) continue;
		}
		if (end === start) continue;
		out += text.slice(from, start) + (cover ? cover(text.slice(start, end)) : hidden);
		from = end;
		// the quote that closed the value may be the character before the next name
		FIELD.lastIndex = end - 1;
	}
	return from === 0 ? text : out + text.slice(from);
}

/** Where the value of a field that starts at `start` ends, whatever it is: quoted, a list, an object or bare. */
export function endOfValue(text: string, start: number): number {
	MARK.lastIndex = start;
	const mark = MARK.exec(text)?.[0];
	if (mark) {
		const end = closing(text, start + mark.length, mark);
		return end < 0 ? text.length : end;
	}
	if (text[start] === '{' || text[start] === '[') return endOfGroup(text, start);
	return endOfBare(text, start, PHRASE);
}
