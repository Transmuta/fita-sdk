// The health probe, failing: even with an error, the routine doesn't become a trace (contract/routine.json).
import { fita } from '@fita-sh/node';

export function GET() {
	fita.info('health probed');
	return new Response('', { status: 503 });
}
