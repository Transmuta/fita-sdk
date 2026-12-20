// The scenario of the end-to-end test in the browser (e2e/README.md, "In the browser"): a fake shop on this
// machine, with the built package, opened in a real Chromium. The page runs the scenario and says what did not
// match; from here, the shop checks that the traceparent reached it. Everything comes from the environment:
// FITA_PUBLIC_KEY, FITA_HOST, FITA_RELEASE (the code of the run) and FITA_SITE_PORT (the shop's port).
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import http from 'node:http';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

import { chromium } from 'playwright-core';
import { build } from 'tsdown';

const {
	FITA_PUBLIC_KEY: key,
	FITA_HOST: host,
	FITA_RELEASE: run = '',
	FITA_SITE_PORT
} = process.env;
const port = Number(FITA_SITE_PORT);
// The shop's page puts together the built packages and rrweb, as a site's bundler would.
// Inside the package (e2e/generated, out of git): the bundler does not resolve an entry outside the project
const dir = fileURLToPath(new URL('./generated/', import.meta.url));
mkdirSync(dir, { recursive: true });
const entry = join(dir, 'page.js');
writeFileSync(
	entry,
	`export { fita } from ${JSON.stringify(fileURLToPath(new URL('../dist/index.js', import.meta.url)))};\n` +
		`export { replay } from ${JSON.stringify(fileURLToPath(new URL('../../browser-replay/dist/index.js', import.meta.url)))};\n`
);
await build({
	entry: { fita: entry },
	// output in another folder: tsdown cleans the output folder first, and would take the entry with it
	outDir: join(dir, 'output'),
	format: 'esm',
	platform: 'browser',
	dts: false,
	noExternal: [/.*/],
	config: false,
	logLevel: 'silent',
	fixedExtension: false,
	hash: false
});
const bundle = readFileSync(join(dir, 'output', 'fita.js'));

const page = `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>Test shop</title></head>
<body><h1>Shop</h1><button id="buy">Buy</button>
<script type="module">
import { fita, replay } from '/fita.js';
const problems = [];
const expect = (what, got, want) => {
	if (got !== want) problems.push(what + ': got ' + JSON.stringify(got) + ', expected ' + JSON.stringify(want));
};
window.__scenario = (async () => {
	fita.init({ key: ${JSON.stringify(key)}, host: ${JSON.stringify(host)}, release: ${JSON.stringify(run)}, service: 'scenario', replay: replay({ sampleRate: 0, onError: 0 }) });
	// the code records nothing: what turns on session replay and traces is the choice made in Fita
	expect('flag before the rules', fita.flag('new-checkout', false), false);
	expect('ready', await fita.ready(5000), true);
	fita.identify('u_4932', { email: 'ana@example.com', company: 'Shop X' });
	expect('ready after identify', await fita.ready(5000), true);
	expect('new-checkout', fita.flag('new-checkout', false), true);
	expect('internal-limit (not marked for the browser)', fita.flag('internal-limit', false), false);
	fita.track('purchased', { revenue: 129.9, order: 88231 });
	fita.info('charging order', { order: 88231, password: 'must-not-leak', cpf: '529.982.247-25' });
	console.warn('order 88231 confirmed');
	const id = fita.captureError(new Error('gateway down ${run}', { cause: new Error('database timeout') }), { order: 88231 });
	expect('error id', typeof id === 'string' && /^[0-9a-f]{32}$/.test(id), true);
	setTimeout(() => { throw new TypeError('unhandled crash ${run}'); }, 0);
	const answer = await fetch('/api/order?token=must-not-leak');
	expect('the shop answered', answer.status, 200);
	// the user's click, and the request that comes out of it
	const bought = new Promise((done) => {
		document.getElementById('buy').onclick = () =>
			done(fetch('/api/checkout?token=must-not-leak', { method: 'POST' }));
	});
	document.getElementById('buy').click();
	expect('the purchase answered', (await bought).status, 201);
	// the replay sends its first chunk after 1 s
	await new Promise((r) => setTimeout(r, 1500));
	expect('close', await fita.close(10000), true);
	return problems;
})();
</script></body></html>`;

let traceparent = null;
let bought = null;
const server = http.createServer((req, res) => {
	if (req.url === '/') res.writeHead(200, { 'content-type': 'text/html; charset=utf-8' }).end(page);
	else if (req.url === '/fita.js')
		res.writeHead(200, { 'content-type': 'text/javascript' }).end(bundle);
	else if (req.url?.startsWith('/api/order')) {
		traceparent = req.headers['traceparent'] ?? null;
		res.writeHead(200, { 'content-type': 'application/json' }).end('{"ok":true}');
	} else if (req.url?.startsWith('/api/checkout')) {
		bought = req.headers['traceparent'] ?? null;
		res.writeHead(201, { 'content-type': 'application/json' }).end('{"ok":true}');
	} else res.writeHead(404).end();
});
await new Promise((resolve) => server.listen(port, '127.0.0.1', resolve));

const browser = await chromium.launch({ headless: true });
const problems = [];
try {
	const tab = await browser.newPage();
	const warnings = [];
	tab.on('console', (m) => {
		if (m.text().includes('[fita]')) warnings.push(m.text());
	});
	await tab.goto(`http://127.0.0.1:${port}/`);
	problems.push(...(await tab.evaluate(() => window.__scenario)));
	for (const [call, got] of [
		['the order', traceparent],
		['the purchase', bought]
	])
		if (!/^00-[0-9a-f]{32}-f17af17a[0-9a-f]{8}-01$/.test(got ?? ''))
			problems.push(`the traceparent did not reach the shop, with ${call}: ${got}`);
	if (warnings.length)
		problems.push(`the SDK warned on the site's console: ${warnings.join(' | ')}`);
} finally {
	await browser.close();
	server.close();
}

if (problems.length > 0) {
	process.stderr.write(`the scenario failed:\n${problems.map((p) => `  ${p}`).join('\n')}\n`);
	process.exit(2);
}
