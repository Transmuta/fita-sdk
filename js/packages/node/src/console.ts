/** What the app writes with `console.*` also becomes a Fita log, and still shows in the console as before. */

import { watchConsole as watch } from '../../shared/src/console.ts';
import type { Policy } from '../../shared/src/redact.ts';
import { attempt, isError, UNREADABLE } from '../../shared/src/safe.ts';
import type { Guard } from './guard.ts';
import { messageText } from './message.ts';
import type { Fields, Level } from './types.ts';

function errorFields(error: Error): Fields {
	const read = (name: 'name' | 'message' | 'stack') => attempt(() => error[name], UNREADABLE);
	return { error: { name: read('name'), message: read('message'), stack: read('stack') } };
}

/** Starts reading the console. Returns how to undo it: a method someone else replaced later stays as it is. */
export function watchConsole(
	out: Console,
	policy: Policy,
	guard: Guard,
	onWrite: (level: Level, message: string, fields: Fields | undefined) => void
): () => void {
	return watch(
		out,
		() => true,
		(level, args) =>
			guard.run('console', undefined, () => {
				const error = args.find(isError);
				onWrite(level, messageText(args, policy), error ? errorFields(error) : undefined);
			})
	);
}
