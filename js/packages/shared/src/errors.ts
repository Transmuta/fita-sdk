/**
 * The error in the Sentry format, which Fita's ingestion reads (`POST /api/<n>/envelope/`). Using their protocol,
 * and not one of our own, is what lets the same server accept both the Sentry SDKs and Fita's without two entry
 * points.
 *
 * The stack from V8 (Node, Chrome, Edge), Firefox and Safari goes from newest to oldest; in Sentry the order is the
 * opposite, and the last line is where it broke. The `cause` chain goes from the deepest cause to the error the app
 * saw, which comes last; the errors inside an `AggregateError` come right before it. No local variables and no source code: only file, line and function.
 */

import { innerErrors } from './error-details.ts';
import { textOf, type Policy } from './redact.ts';
import { attempt, isError, isObject, messageOf, UNREADABLE } from './safe.ts';

export type Frame = {
	filename: string;
	abs_path?: string;
	function?: string;
	lineno?: number;
	colno?: number;
	in_app: boolean;
};

export type ExceptionValue = { type: string; value: string; stacktrace?: { frames: Frame[] } };

const MAX_FRAMES = 50;
const MAX_CAUSES = 5;
// the chain and the errors inside an `AggregateError`, together
const MAX_VALUES = 10;

// Both read a line already stripped of the spaces at its ends and that ends in the line and column (`PLACE`). The
// stack starts with the error's message, which carries outside input: with the spaces inside the expression, and
// without checking the end first, a 100 KB message made the search backtrack and stopped the app for seconds.
const PLACE = /:\d+:\d+\)?$/;
// `at function (file:line:column)`, `at file:line:column`, `at async function (…)`
const V8_LINE = /^at (?:(?:async )?(.+?) \()?(.+?):(\d+):(\d+)\)?$/;
// Firefox and Safari: `function@file:line:column` or `@file:line:column`
const GECKO_LINE =
	/^(?:([^@]*)@)?((?:https?|file|blob|webpack|chrome-extension|moz-extension):.+?):(\d+):(\d+)$/;

// Nitro's build (Nuxt's server) bundles its runtime, with h3 and ofetch, into one chunk of its own, apart from the
// app's routes: the framework's code, as `node_modules` is. Counted as the app's, ofetch's retry of a failed internal
// call made the same throw two issues, one per path through it.
const NITRO_RUNTIME = '/.output/server/chunks/nitro/';

/** The stack frames from V8, oldest to newest. */
export function parseStack(stack: string | undefined): Frame[] {
	if (!stack) return [];
	const frames: Frame[] = [];
	for (const raw of stack.split('\n')) {
		if (frames.length >= MAX_FRAMES) break;
		const line = raw.trim();
		if (!PLACE.test(line)) continue;
		const m = V8_LINE.exec(line) ?? GECKO_LINE.exec(line);
		if (!m) continue;
		const path = m[2]!.replace(/^file:\/\//, '');
		const frame: Frame = {
			filename: path,
			lineno: Number(m[3]),
			colno: Number(m[4]),
			in_app:
				!path.includes('/node_modules/') &&
				!path.includes(NITRO_RUNTIME) &&
				!path.startsWith('node:') &&
				!path.startsWith('internal/')
		};
		if (m[1]) frame.function = m[1];
		if (path.startsWith('/')) frame.abs_path = path;
		frames.push(frame);
	}
	return frames.reverse();
}

/** The messages inside an error without one: Node gives none to a connection refused at every address it tried. */
const innerMessages = (error: Error): string =>
	[...new Set(innerErrors(error).map(messageOf))].filter(Boolean).slice(0, 3).join('; ');

function oneValue(error: unknown, policy: Policy | undefined): ExceptionValue {
	// `throw 'text'` and the like: no stack, with the value as the message
	if (!isError(error)) return { type: 'Error', value: textOf(error, policy) };
	// each field on its own: an error with a broken getter still reports the rest
	const stack = attempt<unknown>(() => error.stack, undefined);
	const frames = parseStack(typeof stack === 'string' ? stack : undefined);
	const value: ExceptionValue = {
		type: attempt(() => error.name || 'Error', 'Error'),
		value: attempt(() => String(error.message ?? ''), UNREADABLE) || innerMessages(error)
	};
	if (frames.length > 0) value.stacktrace = { frames };
	return value;
}

/**
 * The error chain, from the deepest cause to the error itself, in Sentry's `exception.values` format. Never throws.
 * With `policy`, an object thrown in place of an error has its fields redacted by name before it becomes text.
 */
export function exceptionValues(error: unknown, policy?: Policy): ExceptionValue[] {
	// `captureError(undefined)`, `Promise.reject()`: an event with no exception would be a blank error in Fita
	if (error == null) return [{ type: 'Error', value: `No error was given (${String(error)})` }];
	const chain: ExceptionValue[] = [];
	const seen = new Set<unknown>();
	let current: unknown = error;
	for (let depth = 0; current != null && depth < MAX_CAUSES && !seen.has(current); depth++) {
		if (chain.length >= MAX_VALUES) break;
		seen.add(current);
		chain.push(oneValue(current, policy));
		const link: unknown = current;
		for (const inner of isError(link) ? innerErrors(link) : []) {
			if (seen.has(inner) || chain.length >= MAX_VALUES) continue;
			seen.add(inner);
			chain.push(oneValue(inner, policy));
		}
		current = isError(link) ? attempt(() => link.cause, undefined) : undefined;
	}
	return chain.reverse();
}

/** `bytes` bytes from the cryptographic generator, in hexadecimal. */
export function randomHex(bytes: number): string {
	const random = globalThis.crypto.getRandomValues(new Uint8Array(bytes));
	return Array.from(random, (b) => b.toString(16).padStart(2, '0')).join('');
}

/** An event id: 32 hexadecimal characters, as Sentry requires. */
export const eventId = (): string => randomHex(16);

export type SentErrors = {
	/** The id of this error's event, if it was already sent. */
	idOf(error: unknown): string | undefined;
	remember(error: unknown, id: string): void;
};

/**
 * The errors already sent: the same object goes only once. One the app handled and threw again comes back, as
 * unhandled. Text thrown in place of an error has no identity, and always goes.
 */
export function createSentErrors(): SentErrors {
	const ids = new WeakMap<object, string>();
	return {
		idOf: (error) => (isObject(error) ? ids.get(error) : undefined),
		remember(error, id) {
			if (isObject(error)) ids.set(error, id);
		}
	};
}

/** The Sentry envelope with one event: header, item header and the event, one per line. */
export function envelope(
	event: Record<string, unknown> & { event_id: string },
	sdk: { name: string; version: string }
): string {
	const body = JSON.stringify(event);
	const length = new TextEncoder().encode(body).length;
	const header = JSON.stringify({
		event_id: event.event_id,
		sent_at: new Date().toISOString(),
		sdk
	});
	return `${header}\n${JSON.stringify({ type: 'event', length })}\n${body}\n`;
}
