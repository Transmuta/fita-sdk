// The browser half of the framework scenarios (e2e/README.md, "In a framework"): a real Chromium opens the built app,
// and the errors the framework caught there are read from what the page sent to Fita.
//
// With FITA_PUBLIC_KEY, the page talks to the test Fita for real, and this only watches. Without it (the scenarios
// run with the secret key, which a page refuses), the page gets a placeholder public key and this plays Fita's part:
// it answers the page's calls to FITA_HOST and keeps what they carried. Either way, the checks are the same.
import { chromium } from 'playwright-core';

// a test key, which says what it is: it never reaches a Fita
const PLACEHOLDER = 'fita_br_pub_test1234567890';

/** The public key and host the page is built or served with. */
export function browserKey() {
	return {
		key: process.env.FITA_PUBLIC_KEY || PLACEHOLDER,
		host: process.env.FITA_HOST ?? 'http://127.0.0.1:9',
		real: Boolean(process.env.FITA_PUBLIC_KEY)
	};
}

const errorOf = (body) => {
	try {
		return JSON.parse(body.split('\n')[2]);
	} catch {
		return undefined;
	}
};

/**
 * Opens `url`, runs `steps(page)` and waits until the page has sent `want` errors (and `settleMs` more, so a second
 * copy would show), up to `timeoutMs`. Returns the error events the page sent, and what the page wrote with `[fita]`.
 */
export async function inBrowser(
	url,
	steps,
	{ want = 1, settleMs = 2500, timeoutMs = 20_000 } = {}
) {
	const { host, real } = browserKey();
	const errors = [];
	const warnings = [];
	const browser = await chromium.launch({ headless: true });
	try {
		const page = await browser.newPage();
		page.on('console', (m) => {
			if (m.text().includes('[fita]')) warnings.push(m.text());
		});
		const keep = (request) => {
			if (request.url().startsWith(`${host}/api/1/envelope/`)) {
				const event = errorOf(request.postData() ?? '');
				if (event) errors.push(event);
			}
		};
		if (real) page.on('request', keep);
		else
			await page.route(`${host}/**`, (route) => {
				const request = route.request();
				keep(request);
				const path = new URL(request.url()).pathname;
				const body = path === '/v1/flags' ? '{"flags":{}}' : '{}';
				return route.fulfill({
					status: 200,
					contentType: 'application/json',
					headers: {
						'access-control-allow-origin': '*',
						'access-control-allow-headers': '*',
						'access-control-allow-methods': '*'
					},
					body
				});
			});
		await page.goto(url);
		await steps(page);
		for (let waited = 0; errors.length < want && waited < timeoutMs; waited += 100)
			await page.waitForTimeout(100);
		await page.waitForTimeout(settleMs);
	} finally {
		await browser.close();
	}
	return { errors, warnings };
}

/** What doesn't match in the error a framework caught in the browser: once, unhandled, and with the route's template. */
export function checkCaught(errors, { message, mechanism, route, address }) {
	const problems = [];
	const mine = errors.filter((e) => e?.exception?.values?.at(-1)?.value === message);
	if (mine.length !== 1)
		problems.push(`the browser error "${message}" was sent ${mine.length} times, expected once`);
	const [event] = mine;
	if (!event) return problems;
	const { mechanism: got } = event.exception.values.at(-1);
	if (got?.type !== mechanism || got?.handled !== false)
		problems.push(
			`the browser error's mechanism: ${JSON.stringify(got)}, expected ${mechanism}, unhandled`
		);
	if (event.request?.url !== route)
		problems.push(
			`the browser error's address: ${JSON.stringify(event.request)}, expected the route ${route}`
		);
	// the steps before the error keep the pages' paths, as for any error on the page
	const rest = { ...event };
	delete rest.breadcrumbs;
	if (address && JSON.stringify(rest).includes(address))
		problems.push(`the browser error carries the filled-in address (${address})`);
	const others = errors.filter((e) => e?.exception?.values?.at(-1)?.value !== message);
	if (others.length)
		problems.push(
			`the browser sent other errors: ${others.map((e) => e?.exception?.values?.at(-1)?.value).join(' | ')}`
		);
	return problems;
}
