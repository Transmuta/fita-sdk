// The browser's hooks where a SvelteKit 3 or Nuxt 4 app puts them (the frameworks' types are in
// ../../shared/test/types). `pnpm check` compiles this file: a hook that stops fitting fails it.
import { defineNuxtPlugin } from '#app';
import type { HandleClientError } from '@sveltejs/kit/hooks';

import { fita } from '../src/index.ts';
import { fitaNuxt } from '../src/nuxt.ts';
import { fitaHandleError } from '../src/sveltekit.ts';

// src/hooks.client.ts: the app's own hook keeps its type; none at all fits too
const yours: HandleClientError = ({ kind }) => ({ message: kind, ref: 'client' });
export const handleError: HandleClientError = fitaHandleError(fita, yours);
export const handleErrorAlone: HandleClientError = fitaHandleError(fita);

// plugins/fita.client.ts
export const nuxt: unknown = defineNuxtPlugin((nuxtApp) => fitaNuxt(fita, nuxtApp));
