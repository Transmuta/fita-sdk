// Drives the built SvelteKit app (e2e/sveltekit.sh) through the end-to-end scenario (e2e/README.md), with the shared
// driver (../drive.mjs): the server's requests, then the browser's.
//
//   node drive.mjs scenario   the requests of the scenario, a navigation that breaks in the browser, then the SDK closes
//   node drive.mjs crash      an error escapes outside any request: exits with the server's code
import { fileURLToPath } from 'node:url';

import { checkCaught, inBrowser } from '../browser.mjs';
import { drive } from '../drive.mjs';

const run = process.env.FITA_RELEASE ?? '';

await drive({
	cwd: fileURLToPath(new URL('.', import.meta.url)),
	args: ['build/index.js'],
	// what the page's SDK gets (src/env.js, src/hooks.client.js)
	env: (page) => ({
		PUBLIC_FITA_KEY: page.key,
		PUBLIC_FITA_HOST: page.host,
		PUBLIC_FITA_RELEASE: run
	}),
	// a navigation whose load breaks in the browser, and one to the app's error(404), which is an answer
	browser: async (base, expect) => {
		const { errors, warnings } = await inBrowser(`${base}/shop`, async (tab) => {
			// a click before the app hydrates is a plain link, which the server renders
			await tab.waitForLoadState('networkidle');
			await tab.click('a[href="/shop/88231"]');
			await tab.waitForSelector('#error');
			expect('the page that broke shows', await tab.textContent('#error'), '500 Something broke');
			await tab.goto(`${base}/shop`, { waitUntil: 'networkidle' });
			await tab.click('a[href="/shop/missing"]');
			await tab.waitForSelector('#error');
			expect('the missing item shows', await tab.textContent('#error'), '404 No such item');
		});
		return [
			...checkCaught(errors, {
				message: `client crashed ${run}`,
				mechanism: 'sveltekit',
				route: '/shop/[item]',
				address: '88231'
			}),
			...(warnings.length ? [`the SDK warned on the page's console: ${warnings.join(' | ')}`] : [])
		];
	}
});
