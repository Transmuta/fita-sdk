// The end-to-end test scenario (e2e/README.md), with the built packages and tracing on (node --import
// @fita-sh/node-tracing/register). Everything comes from the environment: FITA_KEY, FITA_HOST, FITA_SERVICE and
// FITA_RELEASE (the code of the run).
import http from 'node:http';
import { createRequire } from 'node:module';

import { fita } from '../dist/index.js';

// the app's OpenTelemetry: here, the one @fita-sh/node-tracing installed
const { trace } = createRequire(new URL('../../node-tracing/package.json', import.meta.url))(
	'@opentelemetry/api'
);

const run = process.env.FITA_RELEASE ?? '';
const problems = [];
const expect = (what, got, want) => {
	if (got !== want)
		problems.push(`${what}: got ${JSON.stringify(got)}, expected ${JSON.stringify(want)}`);
};

// a name that looks like a credential's and isn't one: the app lets it through (contract/redact.json, version 2)
fita.init({ redact: { allow: ['token_count'] } });

expect('flag before the rules', fita.flag('new-checkout', false), false);
expect('ready', await fita.ready(5000), true);

// the user's work happens inside a request the app itself receives
const server = http.createServer((req, res) => {
	// the health probe, failing: even with an error, the routine doesn't become a trace (contract/routine.json)
	if (req.url === '/healthz') {
		fita.info('health probed');
		res.writeHead(503).end();
		return;
	}
	// the request without an error: with rate 0, it doesn't become a trace
	if (req.url === '/v1/stock') {
		fita.info('stock checked');
		res.writeHead(200).end();
		return;
	}
	fita.withUser('u_4932', () => {
		expect('new-checkout', fita.flag('new-checkout', false), true);
		expect('internal-limit', fita.flag('internal-limit', false), true);
		fita.identify('u_4932', { email: 'ana@example.com', company: 'Shop X' });
		fita.track('purchased', { revenue: 129.9, order: 88231 });
		fita.info('charging order', {
			order: 88231,
			password: 'must-not-leak',
			cpf: '529.982.247-25',
			prompt_tokens: 812,
			hasPassword: true,
			token_count: 3,
			reset_token: 482913
		});
		console.log('order %d confirmed', 88231);
		// a structured logger's line: its own message, level and fields (contract/log-lines.json)
		console.log(JSON.stringify({ message: 'payment queued', severity: 'warning', gateway: 'pix' }));
		// a span without an error inside the request with an error: it has to arrive with it, at rate 0
		trace.getTracer('scenario').startActiveSpan('check stock', (span) => span.end());
		const cause = new Error('database timeout');
		const id = fita.captureError(new Error(`gateway down ${run}`, { cause }), { order: 88231 });
		expect('error id', typeof id === 'string' && /^[0-9a-f]{32}$/.test(id), true);
		// two calls become a single point, with the sum
		for (let i = 0; i < 2; i++)
			fita.metric(
				'orders.paid',
				1,
				{ gateway: 'pix', password: 'must-not-leak' },
				{ type: 'counter' }
			);
		fita.metric('queue.emails', 7);
		fita.metric('charge.duration', 0.2, {}, { type: 'histogram', unit: 's' });
		res.writeHead(502).end();
	});
});
await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
const response = await fetch(
	`http://127.0.0.1:${server.address().port}/v1/checkout?token=must-not-leak`
);
expect('the request answered', response.status, 502);
const probe = await fetch(`http://127.0.0.1:${server.address().port}/healthz`);
expect('the health probe answered', probe.status, 503);
const quiet = await fetch(`http://127.0.0.1:${server.address().port}/v1/stock`);
expect('the request without an error answered', quiet.status, 200);
server.close();

expect('close', await fita.close(10_000), true);

if (problems.length > 0) {
	process.stderr.write(`the scenario failed:\n${problems.map((p) => `  ${p}`).join('\n')}\n`);
	process.exit(2);
}
