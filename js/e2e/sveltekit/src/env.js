// What the page may read from the server's environment (SvelteKit 3's `$app/env/public`): the public key and host the
// driver sets for the browser SDK, and the run's code. The secret key (FITA_KEY) never goes to the page.
import { defineEnvVars } from '@sveltejs/kit/env';

const optional = (value) => value;

export const variables = defineEnvVars({
	PUBLIC_FITA_KEY: { public: true, schema: optional },
	PUBLIC_FITA_HOST: { public: true, schema: optional },
	PUBLIC_FITA_RELEASE: { public: true, schema: optional }
});
