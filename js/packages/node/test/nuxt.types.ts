// The Nitro and Nuxt plugins where a Nuxt 4 app puts them (the frameworks' types are in ../../shared/test/types).
// `pnpm check` compiles this file: a plugin that stops fitting fails it.
import { defineNuxtPlugin } from '#app';
import { defineNitroPlugin, type H3Event } from 'nitropack';

import { fita } from '../src/index.ts';
import { fitaNitro, fitaNuxtPage } from '../src/nuxt.ts';

declare function userFromEvent(event: H3Event): Promise<{ id: string } | undefined>;

// server/plugins/fita.ts: the user read with the app's own helper, which takes h3's `H3Event`
export const nitro: unknown = defineNitroPlugin((nitroApp) =>
	fitaNitro(fita, nitroApp, { user: async (event) => (await userFromEvent(event))?.id })
);

// a user the app's middleware puts in `event.context`
export const fromContext: unknown = defineNitroPlugin((nitroApp) =>
	fitaNitro(fita, nitroApp, {
		user: (event) => (event.context['user'] as { id: string } | undefined)?.id
	})
);

// plugins/fita.server.ts
// a body, not an expression: Nuxt types `nuxtApp` from what its plugins return, and the call's type would be circular
export const page: unknown = defineNuxtPlugin((nuxtApp) => {
	fitaNuxtPage(nuxtApp);
});
