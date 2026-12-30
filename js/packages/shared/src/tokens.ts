/**
 * `Bearer …` and a JWT in a text, which no option releases (contract/redact.json, `about`).
 *
 * They go before anything else reads the text. What hides the values of a statement takes a number out of the middle of
 * a token (`Bearer 8S-joRp…`), and what is left no longer looks like one: it would go out.
 */

import { REDACTED } from './redact-objects.ts';
import { COLOUR, SPACE } from './space.ts';

// `Bearer <token>`: 8 token characters or more. Something short and made only of letters is a word ("Bearer
// authentication failed"), and stays.
const BEARER = new RegExp(
	`(^|[^a-z0-9]|${COLOUR})(bearer(?:${COLOUR})?${SPACE}+(?:${COLOUR})?)([a-z0-9._~+/=-]{8,})`,
	'gi'
);
const WORD = /^[a-z]{1,19}\.?$/i;
// A JWT on its own. What comes before can't be from its alphabet: without that, "eyJ" repeated would restart the
// search every three letters.
const JWT = new RegExp(
	String.raw`(^|[^A-Za-z0-9_-]|${COLOUR})eyJ[A-Za-z0-9_-]+\.eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*`,
	'g'
);

/** The text without its tokens. */
export function hideTokens(text: string): string {
	let out = text;
	if (/bearer/i.test(out))
		out = out.replace(BEARER, (all, before: string, word: string, token: string) =>
			WORD.test(token) ? all : before + word + REDACTED
		);
	return out.includes('eyJ') ? out.replace(JWT, `$1${REDACTED}`) : out;
}
