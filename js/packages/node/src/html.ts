/**
 * A value as JSON that can go inside the page's HTML, in a `<script>` or an attribute: `<`, `>` and `&` become
 * their `\u` escapes, so nothing in a value (a flag's value is written in Fita, not in the app) can close the tag or
 * open a comment, and U+2028 and U+2029, which end a line in older JavaScript, too. It reads back as the same value,
 * as JSON and as JavaScript. The same escapes as Rails' `json_escape` and `serialize-javascript`.
 */

const UNSAFE = /[<>&\u2028\u2029]/g;
const ESCAPES: Record<string, string> = {
	'<': '\\u003c',
	'>': '\\u003e',
	'&': '\\u0026',
	'\u2028': '\\u2028',
	'\u2029': '\\u2029'
};

/** What JSON can't say (a cycle, a `BigInt`, `undefined`) becomes `null`; it never throws. */
export function toHtmlJson(value: unknown): string {
	let json: string | undefined;
	try {
		json = JSON.stringify(value);
	} catch {
		json = undefined;
	}
	return (json ?? 'null').replace(UNSAFE, (c) => ESCAPES[c]!);
}
