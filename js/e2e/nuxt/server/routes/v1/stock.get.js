// The request without an error: with rate 0, it doesn't become a trace.
import { fita } from '@fita-sh/node';

export default defineEventHandler(() => {
	fita.info('stock checked');
	return '';
});
