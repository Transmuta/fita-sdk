// Drives the built Next app (e2e/next.sh) through the end-to-end scenario (e2e/README.md), with the shared driver
// (../drive.mjs): the server's requests, then the browser's.
//
//   node drive.mjs scenario   the requests of the scenario, a part that breaks in the browser, then the SDK closes
//   node drive.mjs crash      an error escapes outside any request: Next keeps serving, and the run exits with 1
import { fileURLToPath } from 'node:url';

import { checkCaught, inBrowser } from '../browser.mjs';
import { drive } from '../drive.mjs';

const run = process.env.FITA_RELEASE ?? '';
const here = fileURLToPath(new URL('.', import.meta.url));

await drive({
	cwd: here,
	// `next start`, in this process: with --import, the tracing starts before Next loads anything
	args: ['node_modules/next/dist/bin/next', 'start', '--hostname', '127.0.0.1', '--port', '{port}'],
	survives: true,
	// a part that breaks in the browser after the page rendered, and the app's notFound(), an answer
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
			expect('the missing item shows', await tab.textContent('#error'), '404 Not found');
		});
		return [
			...checkCaught(errors, {
				message: `client crashed ${run}`,
				mechanism: 'nextjs',
				route: '/shop/[item]',
				address: '88231'
			}),
			...(warnings.length ? [`the SDK warned on the page's console: ${warnings.join(' | ')}`] : [])
		];
	}
});
