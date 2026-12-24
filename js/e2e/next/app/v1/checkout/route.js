// The request with an error of the scenario (e2e/README.md), as the logged-in user u_4932 (the session cookie):
// flags, identify, track, logs, the app's span, a captured error and metrics; it answers 502.
import { fita } from '@fita-sh/node';
import { trace } from '@opentelemetry/api';

import { expect } from '../../../lib/problems.js';
import { userId } from '../../../lib/session.js';

const run = process.env.FITA_RELEASE ?? '';

export async function GET() {
	return fita.withUser(await userId(), () => {
		expect('new-checkout', fita.flag('new-checkout', false), true);
		expect('internal-limit', fita.flag('internal-limit', false), true);
		fita.identify('u_4932', { email: 'ana@example.com', company: 'Shop X' });
		fita.track('purchased', { revenue: 129.9, order: 88231 });
		fita.info('charging order', { order: 88231, password: 'must-not-leak', cpf: '529.982.247-25' });
		console.log('order %d confirmed', 88231);
		console.log(JSON.stringify({ message: 'payment queued', severity: 'warning', gateway: 'pix' }));
		trace.getTracer('scenario').startActiveSpan('check stock', (span) => span.end());
		const cause = new Error('database timeout');
		const id = fita.captureError(new Error(`gateway down ${run}`, { cause }), { order: 88231 });
		expect('error id', typeof id === 'string' && /^[0-9a-f]{32}$/.test(id), true);
		for (let i = 0; i < 2; i++)
			fita.metric(
				'orders.paid',
				1,
				{ gateway: 'pix', password: 'must-not-leak' },
				{ type: 'counter' }
			);
		fita.metric('queue.emails', 7);
		fita.metric('charge.duration', 0.2, {}, { type: 'histogram', unit: 's' });
		return new Response('', { status: 502 });
	});
}
