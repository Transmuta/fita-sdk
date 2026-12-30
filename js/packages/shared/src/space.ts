/**
 * What is not ASCII and may be part of a word, for the inside of a `[…]`: everything but the spaces of `SPACE`.
 */
export const WIDE: string = String.raw`\u0080-\u0084\u0086-\u009f\u00a1-\u167f\u1681-\u1fff\u200b-\u2027\u202a-\u202e\u2030-\u205e\u2060-\u2fff\u3001-\ufefe\uff00-\uffff`;

/**
 * A space inside a line, for an expression: the ones of the keyboard and the ones a text gets from a page, a document
 * or a phone (`contract/redact.json`, `spaces`). Written out because `\s` is not the same in every language.
 */
export const SPACE: string = String.raw`[ \t\v\f\u0085\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff]`;

/** The colour of a terminal, also written out (`\u001b[32m`), which a logger puts around a word. */
export const COLOUR: string = String.raw`(?:${String.fromCharCode(27)}|\\u001b|\\x1b|\\e|\\033)\[[\d;]{0,20}m`;
