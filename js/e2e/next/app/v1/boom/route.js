// A route that throws, as the session's user: Next answers 500, and onRequestError sends the error once.
import { fita } from '@fita-sh/node';

import { userId } from '../../../lib/session.js';

const run = process.env.FITA_RELEASE ?? '';

export async function GET() {
	return fita.withUser(await userId(), () => {
		throw new Error(`route crashed ${run}`);
	});
}
