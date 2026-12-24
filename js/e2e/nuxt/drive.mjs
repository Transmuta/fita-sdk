// Drives the built Nuxt app (e2e/nuxt.sh) through the end-to-end scenario (e2e/README.md), with the shared driver
// (../drive.mjs): the server's requests, then the browser's.
//
//   node drive.mjs scenario   the requests of the scenario, a navigation that breaks in the browser, then the SDK closes
//   node drive.mjs crash      an error escapes outside any request: Nitro keeps serving, and the run exits with 1
import { fileURLToPath } from 'node:url';

import { checkCaught, inBrowser } from '../browser.mjs';
import { drive } from '../drive.mjs';

const run = process.env.FITA_RELEASE ?? '';

await drive({
	cwd: fileURLToPath(new URL('.', import.meta.url)),
	args: ['.output/server/index.mjs'],
	// what the page's SDK gets: the app's public runtime config (nuxt.config.js)
	env: (page) => ({
		NUXT_PUBLIC_FITA_KEY: page.key,
		NUXT_PUBLIC_FITA_HOST: page.host,
		NUXT_PUBLIC_FITA_RELEASE: run
	}),
	survives: true,
	// a navigation whose page breaks in the browser, and one to the app's 404 (fatal: Nuxt's error page), an answer
	browser: async (base, expect) => {
		const { errors, warnings } = await inBrowser(`${base}/shop`, async (tab) => {
			// a click before the app hydrates is a plain link, which the server renders
			await tab.waitForLoadState('networkidle');
			await tab.click('a[href="/shop/88231"]');
			// Vue's error in a page is not fatal: Nuxt keeps the page, and only the app's error hooks hear it
			await tab.waitForURL('**/shop/88231');
			await tab.waitForTimeout(500);
			await tab.goto(`${base}/shop`, { waitUntil: 'networkidle' });
			await tab.click('a[href="/shop/missing"]');
			await tab.waitForSelector('#error');
			expect('the missing item shows', await tab.textContent('#error'), '404 No such item');
		});
		return [
			...checkCaught(errors, {
				message: `client crashed ${run}`,
				mechanism: 'nuxt',
				route: '/shop/:item',
				address: '88231'
			}),
			...(warnings.length ? [`the SDK warned on the page's console: ${warnings.join(' | ')}`] : [])
		];
	}
});
