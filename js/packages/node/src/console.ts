/** What the app writes with `console.*` also becomes a Fita log, and still shows in the console as before. */

import { watchConsole as watch } from '../../shared/src/console.ts';
import { plainError } from '../../shared/src/error-details.ts';
import { readLogLine } from '../../shared/src/log-lines.ts';
import type { Policy } from '../../shared/src/redact.ts';
import { isError } from '../../shared/src/safe.ts';
import type { Guard } from './guard.ts';
import { messageText } from './message.ts';
import type { Fields, Level } from './types.ts';

/**
 * Starts reading the console. Returns how to undo it: a method someone else replaced later stays as it is. A line
 * written alone as JSON, with its own message (contract/log-lines.json), becomes that message, level and fields.
 */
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
				const line =
					args.length === 1 && typeof args[0] === 'string'
						? readLogLine(args[0], level)
						: undefined;
				if (line) return onWrite(line.level, line.message, line.fields);
				const error = args.find(isError);
				onWrite(level, messageText(args, policy), error ? { error: plainError(error) } : undefined);
			})
	);
}
