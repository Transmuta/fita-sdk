// The health probe, failing: even with an error, the routine doesn't become a trace (contract/routine.json).
import { fita } from '@fita-sh/node';

export default defineEventHandler((event) => {
	fita.info('health probed');
	setResponseStatus(event, 503);
	return '';
});
