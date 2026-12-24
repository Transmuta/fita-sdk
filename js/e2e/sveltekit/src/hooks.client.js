// The app's client hooks, as a customer writes them: the browser SDK with the project's public key, and Fita's
// handleError, which sends what SvelteKit caught while navigating in the browser. The key and the host come from the
// server's environment (PUBLIC_FITA_KEY, PUBLIC_FITA_HOST), set by the driver.
import * as env from '$app/env/public';
import { fita } from '@fita-sh/browser';
import { fitaHandleError } from '@fita-sh/browser/sveltekit';

fita.init({
	key: env.PUBLIC_FITA_KEY ?? '',
	host: env.PUBLIC_FITA_HOST,
	release: env.PUBLIC_FITA_RELEASE,
	service: 'scenario-browser',
	vitals: false
});

/** @type {import('@sveltejs/kit').HandleClientError} */
export const handleError = fitaHandleError(fita, ({ kind }) =>
	kind === 'unknown' ? { message: 'Something broke' } : undefined
);
