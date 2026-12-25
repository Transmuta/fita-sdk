/**
 * `@fita-sh/browser/nuxt`: a Nuxt plugin for the browser, in the shape of `@sentry/nuxt`'s client plugin.
 *
 *   // plugins/fita.client.ts
 *   import { fita } from '@fita-sh/browser'
 *   import { fitaNuxt } from '@fita-sh/browser/nuxt'
 *
 *   export default defineNuxtPlugin((nuxtApp) => {
 *     fita.init({ key: useRuntimeConfig().public.fitaKey })
 *     fitaNuxt(fita, nuxtApp)
 *   })
 *
 * Vue catches what breaks in a component (rendering, a lifecycle hook, a watcher, a setup that throws) and Nuxt turns
 * it into its error page, or a `<NuxtErrorBoundary>` holds it; either way it never escapes to the page, so the browser
 * SDK alone never sees it. Here it is heard through Nuxt's own hooks (`vue:error` and `app:error`), which leave the
 * app's error handler, Nuxt's error page and the console as they were. It goes once, as unhandled, with the route's
 * template (`/orders/:id`, from the page's file), never the filled-in address; an answer the app chose (a
 * `createError` with a 3xx or 4xx) stays out. Nothing here imports Nuxt or Vue, and nothing throws into the app.
 */

import { httpAnswer, unwrapHttp } from '../../shared/src/frameworks.ts';
import { attempt } from '../../shared/src/safe.ts';
import { internalOf } from './internal.ts';
import type { Fita } from './types.ts';

/** The parts of the Nuxt app (`nuxtApp`) read here. */
export type NuxtApp = {
	hook?(name: string, fn: (error: unknown) => void): unknown;
	$router?: { currentRoute?: { value?: { matched?: { path?: unknown }[] } } } | undefined;
};

/** How long after an error the same one, thrown again by the same render, is still that render's. */
const SAME_RENDER_MS = 1000;

/** The error's type, message and the line it broke at (the stack's newest), or `undefined` without a stack. */
function crashSite(error: unknown): string | undefined {
	if (!(error instanceof Error) || typeof error.stack !== 'string') return undefined;
	const line = error.stack.split('\n').find((l) => /:\d+:\d+\)?\s*$/.test(l));
	return line ? `${error.name}\u001f${error.message}\u001f${line.trim()}` : undefined;
}

/** The plugin's body, inside `defineNuxtPlugin`: it listens to Nuxt's error hooks. */
export function fitaNuxt(client: Fita, nuxtApp: NuxtApp): void {
	// Vue evaluates a computed that throws while rendering once more on its way to the error page, and `vue:error`
	// gets a second error object, broken at the same line through other lines of Vue: one bug, sent once. As Sentry's
	// Dedupe, against the last one sent; by the line it broke at, because Vue's own lines differ between the two
	let last: { site: string; at: number } | undefined;
	const repeated = (error: unknown): boolean => {
		const site = crashSite(error);
		const now = Date.now();
		const again = site !== undefined && last?.site === site && now - last.at < SAME_RENDER_MS;
		if (site) last = { site, at: now };
		return again;
	};
	const send = (error: unknown): void =>
		attempt(() => {
			if (httpAnswer(error)) return;
			if (repeated(unwrapHttp(error))) return;
			const path = attempt(
				() => nuxtApp.$router?.currentRoute?.value?.matched?.at(-1)?.path,
				undefined
			);
			// vue-router's `:id()` is `:id` with no pattern of its own
			const route = typeof path === 'string' && path ? path.replace(/\(\)/g, '') : undefined;
			internalOf(client)?.capture(unwrapHttp(error), 'nuxt', route);
		}, undefined);
	for (const name of ['vue:error', 'app:error'])
		attempt(() => nuxtApp?.hook?.(name, send), undefined);
}
