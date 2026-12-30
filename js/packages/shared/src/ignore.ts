/**
 * `ignoreErrors` (contract/ignore_errors.json), as in Sentry: errors that never go to Fita, by their type or message.
 * A text matches when it appears, with the same case, in the message or in `Type: message`; an expression, when it
 * finds itself in either. An empty text matches nothing: it would ignore every error.
 */

import { attempt } from './safe.ts';

export type Matcher = string | RegExp;

const isRegExp = (value: unknown): value is RegExp => attempt(() => value instanceof RegExp, false);

/** The app's patterns, read with care: what is neither a text nor an expression is left out, with a warning. */
export function ignoreMatchers(value: unknown, warn: (message: string) => void): Matcher[] {
	if (value === undefined) return [];
	if (!Array.isArray(value)) {
		warn('ignoreErrors must be a list of texts or regular expressions: none is ignored.');
		return [];
	}
	const kept = value.filter(
		(item): item is Matcher => (typeof item === 'string' && item !== '') || isRegExp(item)
	);
	if (kept.length !== value.filter((item) => item !== '').length)
		warn('ignoreErrors takes texts and regular expressions: the other items are left out.');
	return kept;
}

/** Whether an error of this type and message is one the app chose not to send. */
export function isIgnored(matchers: readonly Matcher[], type: string, message: string): boolean {
	if (matchers.length === 0) return false;
	const texts = [message, `${type}: ${message}`];
	return matchers.some((m) =>
		texts.some((text) =>
			typeof m === 'string'
				? text.includes(m)
				: attempt(() => {
						// a global or sticky expression remembers where it stopped: start over each time
						m.lastIndex = 0;
						return m.test(text);
					}, false)
		)
	);
}
