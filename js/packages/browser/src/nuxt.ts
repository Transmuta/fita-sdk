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

/** The plugin's body, inside `defineNuxtPlugin`: it listens to Nuxt's error hooks. */
export function fitaNuxt(client: Fita, nuxtApp: NuxtApp): void {
	const send = (error: unknown): void =>
		attempt(() => {
			if (httpAnswer(error)) return;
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
