/**
 * A rule that takes whole pieces out of a text, before the ones that look for a statement and for what a driver says
 * around it: a piece may have the very words that tell the others what the text is. `insert … values ('ana', 'command
 * {') - duplicate key`, read after the cut, is no longer a statement.
 *
 * So the others read the text twice, as it came and without the pieces, and only what both of them leave stays. It is
 * so for any rule, and none of them has to know the others.
 */

import { REDACTED } from './redact-objects.ts';
import { COLOUR } from './space.ts';

/** A piece of a text and what goes in its place. */
export type Edit = {
	from: number;
	to: number;
	instead: string;
	/** It is a document, whole: what starts inside it, as a sentence in one of its values, also ends inside it. */
	isWhole?: boolean;
};
type Span = [from: number, to: number];

const COLOUR_ALL = new RegExp(COLOUR, 'gi');

/** Which pieces of `text` are not in `hidden`, where each one became the mark; nothing, when it is another text. */
function spansOf(text: string, hidden: string): Span[] | undefined {
	const kept = hidden.split(REDACTED);
	const last = kept.pop()!;
	const spans: Span[] = [];
	let at = 0;
	for (const [i, piece] of kept.entries()) {
		const found = i === 0 ? (text.startsWith(piece) ? 0 : -1) : text.indexOf(piece, at);
		if (found < 0) return undefined;
		if (i > 0) spans.push([at, found]);
		at = found + piece.length;
	}
	const end = text.length - last.length;
	if (end < at || !text.endsWith(last)) return undefined;
	if (kept.length > 0) spans.push([at, end]);
	return kept.length > 0 || end === 0 ? spans : undefined;
}

/**
 * What `others` leave of the text and of the text without the pieces that `rule` takes. They are told whether it took
 * any: a text with a database's log in it is not only the app's.
 */
export function keepBoth(
	text: string,
	rule: (text: string) => Edit[],
	others: (text: string, isFound: boolean) => string
): string {
	const edits = rule(text);
	if (edits.length === 0) return others(text, false);
	let without = '';
	let done = 0;
	/** Where each edit is in the text without the pieces. */
	const places: Span[] = [];
	for (const { from, to, instead } of edits) {
		without += text.slice(done, from) + instead;
		places.push([without.length - instead.length, without.length]);
		done = to;
	}
	without += text.slice(done);

	const read = others(text, true);
	const readWithout = others(without, true);
	if (read === text) return readWithout;
	const spans = spansOf(text, read);
	const spansWithout = spansOf(without, readWithout);
	if (!spans || !spansWithout) {
		// the log of a query goes out without its colours
		const plain = text.replace(COLOUR_ALL, '');
		// one inside another leaves a new one: taking them out one by one could take forever
		const isPlain = plain !== text && plain.search(COLOUR_ALL) < 0;
		return isPlain ? keepBoth(plain, rule, others) : REDACTED;
	}

	// the first reading's, where they are in the text without the pieces
	const more: Span[] = [];
	const add = (from: number, to: number, by: number) => {
		if (to > from) more.push([from + by, to + by]);
	};
	let next = 0;
	/** How further on a place after the edits already seen is. */
	let by = 0;
	for (const [from, to] of spans) {
		let at = from;
		for (; next < edits.length && edits[next]!.from < to; next++) {
			const edit = edits[next]!;
			add(at, edit.from, by);
			if (edit.to > to) {
				at = to;
				break;
			}
			by = places[next]![1] - edit.to;
			at = edit.isWhole && from >= edit.from && from < edit.to ? to : Math.max(at, edit.to);
		}
		add(at, to, by);
	}
	let seen = 0;
	const isIn = ([from, to]: Span) => {
		while (seen < spansWithout.length && spansWithout[seen]![1] < to) seen++;
		return seen < spansWithout.length && spansWithout[seen]![0] <= from;
	};
	if (more.every(isIn)) return readWithout;

	return cut(without, [...spansWithout, ...more]);
}

/**
 * What any of the readings hides. `read` gives, for each one, the text it read and what it left of it; that text is the
 * one that came, or one as long as it, where some words are blank.
 */
export function hideAny(text: string, read: (text: string) => [string, string][]): string {
	const spans: Span[] = [];
	for (const [own, left] of read(text)) {
		const found = spansOf(own, left);
		if (!found) {
			// the log of a query goes out without its colours
			const plain = text.replace(COLOUR_ALL, '');
			const isPlain = plain !== text && plain.search(COLOUR_ALL) < 0;
			return isPlain ? hideAny(plain, read) : REDACTED;
		}
		for (const span of found) spans.push(span);
	}
	return cut(text, spans);
}

/** The text, as long as it came, with `x` in the place of what `hidden` has the mark for. */
export function blankHidden(text: string, hidden: string): string {
	const spans = hidden === text ? undefined : spansOf(text, hidden);
	if (!spans) return text;
	let out = '';
	let at = 0;
	for (const [from, to] of spans) {
		out += text.slice(at, from) + 'x'.repeat(to - from);
		at = to;
	}
	return out + text.slice(at);
}

/** The text with the mark in the place of the spans, one for the ones that touch. */
function cut(text: string, spans: Span[]): string {
	let out = '';
	let end = 0;
	for (const [from, to] of spans.sort((a, b) => a[0] - b[0])) {
		if (from > end || (from === 0 && end === 0)) out += text.slice(end, from) + REDACTED;
		end = Math.max(end, to);
	}
	return out + text.slice(end);
}
