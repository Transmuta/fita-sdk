// The server hooks where a SvelteKit 3 app puts them, with its own `App.Locals` and `App.Error` (the frameworks' types
// are in ../../shared/test/types). `pnpm check` compiles this file: a hook that stops fitting fails it.
import type { Handle, HandleServerError } from '@sveltejs/kit/hooks';
import { sequence } from '@sveltejs/kit/hooks';

import { fita } from '../src/index.ts';
import { fitaHandle, fitaHandleError } from '../src/sveltekit.ts';

const auth: Handle = async ({ event, resolve }) => resolve(event);

// the README's: first in `sequence`, typed by SvelteKit's `Handle`
export const handle: Handle = sequence(
	fitaHandle(fita, { user: (event) => event.locals.user?.id }),
	auth
);

// in a constant of its own, outside `sequence`: `locals` is the app's `App.Locals`
const fitaHook = fitaHandle(fita, { user: (event) => event.locals.user?.id });
export const handleAfter: Handle = sequence(auth, fitaHook);
export const handleAlone: Handle = fitaHook;

// a user read from the request itself, with a promise
export const handleAsync: Handle = fitaHandle(fita, {
	user: async (event) => event.request.headers.get('x-user')
});

// the app's own `handleError`, typed by SvelteKit, keeps its type; none at all fits too
const yours: HandleServerError = ({ kind }) => ({ message: kind, ref: 'abc' });
export const handleError: HandleServerError = fitaHandleError(fita, yours);
export const handleErrorAlone: HandleServerError = fitaHandleError(fita);
export const handleErrorDefault: HandleServerError = fitaHandleError();
