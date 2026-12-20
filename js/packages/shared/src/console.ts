/**
 * What the app writes with `console.*`, to become a Fita log or a breadcrumb before an error. The console keeps
 * writing as usual.
 */

import type { Level } from './options.ts';
import { textOf, type Policy } from './redact.ts';
import { attempt, isError, UNREADABLE } from './safe.ts';

type Method = 'debug' | 'log' | 'info' | 'warn' | 'error';
type Writer = (this: unknown, ...args: unknown[]) => void;

const METHODS: readonly (readonly [Method, Level])[] = [
	['debug', 'debug'],
	['log', 'info'],
	['info', 'info'],
	['warn', 'warn'],
	['error', 'error']
];

/**
 * Starts reading the levels that `wants` accepts. `onWrite` runs inside the app's `console`, and must not throw.
 * Returns how to undo it: a method someone else replaced later stays as it is, and ours just passes through.
 */
export function watchConsole(
	out: Console,
	wants: (level: Level) => boolean,
	onWrite: (level: Level, args: unknown[]) => void
): () => void {
	const target = out as unknown as Record<Method, Writer>;
	let on = true;
	const undo = METHODS.map(([method, level]) => {
		const before = target[method];
		if (!wants(level) || typeof before !== 'function') return () => {};
		const patched: Writer = function (...args) {
			before.apply(this ?? out, args);
			if (on) onWrite(level, args);
		};
		target[method] = patched;
		return () => {
			if (target[method] === patched) target[method] = before;
		};
	});
	return () => {
		on = false;
		for (const restore of undo) restore();
	};
}

/** What was written, on a single line and already redacted by field name: for an error, its type and message. */
export function consoleText(args: unknown[], policy: Policy): string {
	return args
		.map((arg) =>
			isError(arg) ? attempt(() => `${arg.name}: ${arg.message}`, UNREADABLE) : textOf(arg, policy)
		)
		.join(' ');
}
