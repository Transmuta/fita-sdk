// The app's browser plugin, as a customer writes it: the browser SDK with the project's public key, and Fita's
// plugin, which hears what Vue and Nuxt caught.
import { fita } from '@fita-sh/browser';
import { fitaNuxt } from '@fita-sh/browser/nuxt';

export default defineNuxtPlugin((nuxtApp) => {
	const { fitaKey, fitaHost, fitaRelease } = useRuntimeConfig().public;
	fita.init({
		key: fitaKey,
		host: fitaHost,
		release: fitaRelease,
		service: 'scenario-browser',
		vitals: false
	});
	fitaNuxt(fita, nuxtApp);
});
