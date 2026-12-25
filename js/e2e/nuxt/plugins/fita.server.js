// The page's route for the server (/shop/:item), which Nitro alone only knows as its catch-all.
import { fitaNuxtPage } from '@fita-sh/node/nuxt';

export default defineNuxtPlugin((nuxtApp) => {
	fitaNuxtPage(nuxtApp);
});
