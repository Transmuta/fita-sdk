// The Worker of the end-to-end scenario (e2e/README.md), as a customer writes one: `withFita` around the handlers,
// the options from `env`, the user per request with `forUser`. No OpenTelemetry on the edge: the scenario's span and
// metrics don't apply, and the console line is a log of its own.
import { fita, withFita } from '@fita-sh/edge';

const problems = [];
const expect = (what, got, want) => {
	if (got !== want)
		problems.push(`${what}: got ${JSON.stringify(got)}, expected ${JSON.stringify(want)}`);
};
let first = true;

// the error that escapes, from a function of its own (as in the other languages' scenario): Fita groups an issue by the
// error's type and the function it came from, and the handled one is thrown in `fetch`
function crash(run) {
	throw new Error(`unhandled crash ${run}`);
}

const json = (body, status = 200) =>
	new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json' } });

export default withFita(
	(env) => ({
		key: env.FITA_KEY,
		host: env.FITA_HOST,
		service: env.FITA_SERVICE,
		release: env.FITA_RELEASE
	}),
	{
		async fetch(request, env, ctx) {
			const run = env.FITA_RELEASE ?? '';
			const { pathname } = new URL(request.url);
			const app = fita.withExecutionContext(ctx);
			if (first) {
				first = false;
				expect('flag before the rules', app.flag('new-checkout', false), false);
				expect('ready', await app.ready(5000), true);
			}
			const session = request.headers.get('cookie')?.match(/session=([^;]+)/)?.[1];
			const me = session ? app.forUser(session) : app;

			if (pathname === '/v1/checkout') {
				expect('new-checkout', me.flag('new-checkout', false), true);
				expect('internal-limit', me.flag('internal-limit', false), true);
				me.identify(session, { email: 'ana@example.com', company: 'Shop X' });
				me.track('purchased', { revenue: 129.9, order: 88231 });
				me.info('charging order', {
					order: 88231,
					password: 'must-not-leak',
					cpf: '529.982.247-25'
				});
				me.info('order 88231 confirmed');
				const cause = new Error('database timeout');
				const id = me.captureError(
					new Error(`gateway down ${run}`, { cause }),
					{ order: 88231 },
					{
						method: request.method,
						path: pathname
					}
				);
				expect('the error id', /^[0-9a-f]{32}$/.test(id ?? ''), true);
				return json({ ok: false }, 502);
			}
			if (pathname === '/v1/stock') {
				me.info('stock checked');
				return json({ ok: true });
			}
			if (pathname === '/v1/crash') crash(run);
			if (pathname === '/v1/problems') return json(problems);
			if (pathname === '/v1/close') return json({ closed: await fita.close(10_000) });
			return json({ error: 'not found' }, 404);
		}
	}
);
