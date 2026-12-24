/**
 * The message of a log, when the app sends an object instead of text, or through `console.log`. Node writes it as it
 * always has (`util.format`), and here the value of every field with a secret name is removed from what it wrote.
 *
 * It searches the text, and not the object, because what gets written isn't always the object's fields: `Headers`,
 * `URL` and the app's classes write what they keep inside. All outgoing text still goes through the common rule
 * (`shared/src/redact-objects.ts`), which doesn't know what only Node writes: text broken into several lines,
 * `Map(2) {…}`, `<Buffer …>`, `[Symbol(token)]: …`.
 */

import { format, inspect } from 'node:util';

import { bareValue, REDACTED, type Policy } from '../../shared/src/redact.ts';
import { attempt, isObject, UNREADABLE } from '../../shared/src/safe.ts';

// what separates the name from the value: `password: '…'`, `'password' => '…'` (the Map) and `"password":"…"` (%j). A
// colon with no space is something else: a stack line (`token.ts:12:5`), a time, an address.
const SEPARATOR = /=>|":|:(?=\s)/g;
// between the name and the separator: the quote of `'x-api-key':`, the end of `[Symbol(kToken)]:`
const CLOSER = /['"`\])\s]/;
const NOT_NAME = /[{}()[\],'"`\n:]/;
// `TokenExpiredError: 3 attempts`: the start of an error, and not a field
const ERROR_CLASS = /^[A-Z]\w*(?:Error|Exception)$/;

const SPACE = /\s*/y;
// Node breaks long text into several lines: `'…\n' +\n  '…'`
const CONTINUES = /\s*\+\s*(?=['"`])/y;
const NUMBER = /-?\d[^,\s})\]]*/y;
// the class name before the value: `Headers {`, `Map(2) {`
const CLASS = /[\w$]{1,100}(?:\(\d+\))? (?=[[{<])/y;
// `<Buffer 73 65>`, `<ref *1>`
const ANGLE = /<[^>\n]*>/y;

/** Where `pattern` ends, if it matches from `at`; otherwise, `at`. */
function skip(pattern: RegExp, text: string, at: number): number {
	pattern.lastIndex = at;
	return pattern.test(text) ? pattern.lastIndex : at;
}

/** The name that ends at `at`, without looking before `from`. */
function nameBefore(text: string, from: number, at: number): string {
	let end = at;
	while (end > from && CLOSER.test(text[end - 1]!)) end--;
	let start = end;
	while (start > from && !NOT_NAME.test(text[start - 1]!)) start--;
	return text.slice(start, end);
}

/** Where the quoted text that starts at `at` ends. Node writes the line break as `\n`. */
function endOfQuoted(text: string, at: number): number {
	const quote = text[at];
	for (let i = at + 1; i < text.length; i++) {
		if (text[i] === '\\') i++;
		else if (text[i] === quote) return i + 1;
		else if (text[i] === '\n') return i;
	}
	return text.length;
}

/** Where the object or the list that starts at `at` ends, with whatever is inside. */
function endOfGroup(text: string, at: number): number {
	let depth = 0;
	let i = at;
	while (i < text.length) {
		const char = text[i]!;
		if (char === "'" || char === '"' || char === '`') {
			i = endOfQuoted(text, i);
			continue;
		}
		if (char === '{' || char === '[') depth++;
		else if (char === '}' || char === ']') depth--;
		i++;
		if (depth === 0) return i;
	}
	return text.length;
}

/**
 * Where the value that starts at `at` ends, or `at` if there is no value there as Node writes one (a bare word, like
 * `undefined` or the rest of a sentence from the app).
 */
function endOfValue(text: string, at: number): number {
	if (/['"`]/.test(text[at] ?? '')) {
		let end = endOfQuoted(text, at);
		for (;;) {
			const next = skip(CONTINUES, text, end);
			if (next === end) return end;
			end = endOfQuoted(text, next);
		}
	}
	const number = skip(NUMBER, text, at);
	if (number > at) return number;
	// `<ref *1> Foo [bar] {…}`: each piece before the object belongs to the value too
	let end = at;
	let from = skip(CLASS, text, at);
	for (;;) {
		const open = text[from];
		const next = open === '{' || open === '[' ? endOfGroup(text, from) : skip(ANGLE, text, from);
		if (next === from) return end;
		end = next;
		if (text[end] !== ' ') return end;
		from = skip(CLASS, text, end + 1);
	}
}

/** The text Node wrote for an object, without the value of the fields with a secret name. */
function hideFields(text: string, policy: Policy): string {
	let out = '';
	let from = 0;
	SEPARATOR.lastIndex = 0;
	for (let m = SEPARATOR.exec(text); m; m = SEPARATOR.exec(text)) {
		const name = nameBefore(text, from, m.index);
		if (!policy.isSecretName(name) || ERROR_CLASS.test(name)) continue;
		const start = skip(SPACE, text, SEPARATOR.lastIndex);
		const end = endOfValue(text, start);
		if (end === start || !policy.isSecretName(name, bareValue(text.slice(start, end)))) continue;
		out += `${text.slice(from, start)}'${REDACTED}'`;
		from = end;
		SEPARATOR.lastIndex = end;
	}
	return from === 0 ? text : out + text.slice(from);
}

/** What the app sent as a message (or to `console`), as text. Never throws. */
export function messageText(args: unknown[], policy: Policy): string {
	if (!args.some(isObject)) return format(...args);
	const text =
		attempt<string | undefined>(() => format(...args), undefined) ??
		// one of them can't be read: only that one is lost
		format(...args.map((arg) => (isObject(arg) ? attempt(() => inspect(arg), UNREADABLE) : arg)));
	return hideFields(text, policy);
}
