// A load that breaks in the browser, on a navigation: SvelteKit catches it and hands it to the client handleError,
// which sends it once, with the route id (/shop/[item]) and not the item in the address. A missing item is the app's
// error(404): an answer, which stays out.
import { browser } from '$app/environment';
import * as env from '$app/env/public';
import { error } from '@sveltejs/kit';

export function load({ params }) {
	if (!browser) return {};
	if (params.item === 'missing') error(404, 'No such item');
	throw new Error(`client crashed ${env.PUBLIC_FITA_RELEASE ?? ''}`);
}
