// `onRequestError` where a Next 16 app puts it, in `instrumentation.ts` (the frameworks' types are in
// ../../shared/test/types). `pnpm check` compiles this file: a form that stops fitting fails it.
import type { Instrumentation } from 'next';

import { fitaOnRequestError, onRequestError as fitaOnError } from '../src/next.ts';

// the README's: loaded only on the nodejs runtime, typed by Next's own type
export const onRequestError: Instrumentation.onRequestError = async (...args) => {
	if (process.env['NEXT_RUNTIME'] === 'nodejs')
		(await import('../src/next.ts')).onRequestError(...args);
};

// imported directly, and for a client of its own
export const direct: Instrumentation.onRequestError = fitaOnError;
export const ownClient: Instrumentation.onRequestError = fitaOnRequestError();
