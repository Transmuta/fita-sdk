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
