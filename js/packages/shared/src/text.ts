/**
 * The text that goes out is always valid Unicode (`contract/text.json`).
 *
 * JavaScript stores text in UTF-16, and an emoji takes two positions: a `slice` through the middle leaves half of it,
 * and the app may also send one like that. `JSON.stringify` writes it as a lone `\ud83d`, which JavaScript reads
 * back, but Fita rejects: the whole request, with the good items of the batch.
 */

/** The start of the text, up to `max`, without leaving half a character at the end. */
export function cut(text: string, max: number): string {
	if (text.length <= max) return text;
	const last = text.charCodeAt(max - 1);
	return text.slice(0, last >= 0xd800 && last <= 0xdbff ? max - 1 : max);
}

// One JSON escape at a time, so a backslash written in the text (`\\ud83d`) doesn't look like a half: the whole pair,
// the lone half, or any other
const ESCAPE = /\\(?:ud[89ab]\w\w\\ud[c-f]\w\w|(ud[89a-f]\w\w)|[^])/gi;

/**
 * The JSON with each half character replaced by U+FFFD. The new escape is as long as the old one: the `length`
 * already written in the error envelope stays right.
 */
export function wellFormedJson(json: string): string {
	if (!json.includes('\\ud')) return json;
	return json.replace(ESCAPE, (escape, half?: string) => (half ? '\\ufffd' : escape));
}
