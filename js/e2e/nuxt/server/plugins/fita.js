// The app's Nitro plugin, as a customer writes it: the SDK from the environment (FITA_KEY, FITA_HOST, FITA_SERVICE,
// FITA_RELEASE), and Fita's plugin, with the user read from the session cookie.
import { fita } from '@fita-sh/node';
import { fitaNitro } from '@fita-sh/node/nuxt';

import { expect } from '../utils/problems.js';

fita.init();
expect('flag before the rules', fita.flag('new-checkout', false), false);
const ready = fita.ready(5000).then((answer) => expect('ready', answer, true));

export default defineNitroPlugin((nitroApp) => {
	fitaNitro(fita, nitroApp, { user: (event) => getCookie(event, 'session') });
	nitroApp.hooks.hook('request', () => ready);
});
