// The app's server hooks, as a customer writes them: the SDK from the environment (FITA_KEY, FITA_HOST,
// FITA_SERVICE, FITA_RELEASE), the session read into `locals`, and Fita's hooks.
import { sequence } from '@sveltejs/kit/hooks';
import { fita } from '@fita-sh/node';
import { fitaHandle, fitaHandleError } from '@fita-sh/node/sveltekit';

import { expect } from '#lib/server/problems.js';

fita.init();

/** @type {import('@sveltejs/kit').ServerInit} */
export async function init() {
	expect('flag before the rules', fita.flag('new-checkout', false), false);
	expect('ready', await fita.ready(5000), true);
}

/** @type {import('@sveltejs/kit').Handle} */
const session = ({ event, resolve }) => {
	const id = event.cookies.get('session');
	event.locals.user = id ? { id } : undefined;
	return resolve(event);
};

// as the README has it: Fita's first, and the user read once the session is in `locals`
export const handle = sequence(
	fitaHandle(fita, { user: (event) => event.locals.user?.id }),
	session
);

export const handleError = fitaHandleError(fita, ({ status }) => ({
	message: status === 404 ? 'Not found' : 'Something broke'
}));
