/**
 * Which errors a framework caught are failures, and which are answers the app (or the framework) chose: the same rule
 * on the server and in the browser, so an error is judged the same wherever it is caught. Nothing here imports a
 * framework: the shapes are read as they come, and nothing throws.
 */

import { attempt, isObject } from './safe.ts';

const field = (value: unknown, name: string): unknown =>
	attempt(
		() => (isObject(value) ? (value as Record<string, unknown>)[name] : undefined),
		undefined
	);

/**
 * SvelteKit's `handleError` input is a failure: in SvelteKit 3, the `unknown` kind (the app's `error()`, the
 * framework's 404 and a validation failure are answers); in SvelteKit 2, a status of 500 or above, or none.
 */
export function svelteKitFailure(input: unknown): boolean {
	if (!isObject(input)) return false;
	const kind = field(input, 'kind');
	if (kind !== undefined) return kind === 'unknown';
	const status = field(input, 'status');
	return typeof status !== 'number' || status >= 500;
}

/**
 * h3's error (Nitro, Nuxt) is an answer: a 3xx or 4xx the app threw on purpose (`createError({ statusCode: 404 })`),
 * as @sentry/nuxt judges it. One h3 wrapped (`unhandled`), a 500 and an error with no status are failures.
 */
export function httpAnswer(error: unknown): boolean {
	const status = field(error, 'statusCode') ?? field(error, 'status');
	return (
		typeof status === 'number' &&
		status >= 300 &&
		status < 500 &&
		field(error, 'unhandled') !== true
	);
}

/**
 * The error the app threw, when h3 (or Nuxt's `createError`, `showError`) wrapped it in its own: marked `unhandled`,
 * or made from it, with its message and the app's error as the cause. Sent as the app threw it, the same error caught
 * twice (Nuxt's `vue:error`, then `app:error` with the wrapper) goes once.
 */
export function unwrapHttp(error: unknown): unknown {
	const cause = field(error, 'cause');
	if (!isObject(cause)) return error;
	if (field(error, 'unhandled') === true) return cause;
	const status = field(error, 'statusCode') ?? field(error, 'status');
	const message = field(error, 'message');
	return typeof status === 'number' &&
		typeof message === 'string' &&
		message === field(cause, 'message')
		? cause
		: error;
}
