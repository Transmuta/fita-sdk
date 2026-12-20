/**
 * The source map id of each file in the stack, so Fita can find the map the build uploaded.
 *
 * The bundler plugin (Vite, webpack) and `sourcemaps inject` put a snippet in each `.js` that, on load, writes the
 * stack of that moment and the file's id to `globalThis._sentryDebugIds`. The newest line of that stack is the file
 * itself: read with the same `parseStack` as the errors, it gives the same text the error carries.
 *
 * The event gets here **already redacted**, and the id goes in afterwards: an id with many digits can look like a
 * card number. That is why only something shaped like an id gets through, and the file is the text already in the
 * frame, never the one from before redaction.
 */

import { parseStack, type Frame } from './errors.ts';
import { redactText, type Policy } from './redact.ts';

const ID = /^[0-9a-f]{8}(-?[0-9a-f]{4}){3}-?[0-9a-f]{12}$/i;

type Known = { ids: object; size: number; policy: Policy; files: Map<string, string> };
let known: Known | undefined;

/**
 * The id of each file loaded so far, by its redacted name. Rebuilt only when an `import()` brings in another one.
 */
function debugIds(policy: Policy): Map<string, string> | undefined {
	const ids = (globalThis as { _sentryDebugIds?: unknown })._sentryDebugIds;
	if (!ids || typeof ids !== 'object') return undefined;
	const size = Object.keys(ids).length;
	if (known?.ids !== ids || known.size !== size || known.policy !== policy) {
		const files = new Map<string, string>();
		for (const [stack, id] of Object.entries(ids)) {
			const file = parseStack(stack).at(-1)?.filename;
			if (file && typeof id === 'string' && ID.test(id)) files.set(redactText(file, policy), id);
		}
		known = { ids, size, policy, files };
	}
	return known.files;
}

/** The event with `debug_meta.images` for the files in its stack; when none is known, the same event. */
export function withDebugIds<T extends Record<string, unknown>>(event: T, policy: Policy): T {
	const files = debugIds(policy);
	if (!files?.size) return event;
	const values = (event['exception'] as { values?: unknown } | null | undefined)?.values;
	const found = new Map<string, string>();
	for (const value of Array.isArray(values) ? values : []) {
		const frames = (value as { stacktrace?: { frames?: unknown } } | null)?.stacktrace?.frames;
		for (const frame of Array.isArray(frames) ? (frames as (Partial<Frame> | null)[]) : []) {
			const file = frame?.abs_path ?? frame?.filename;
			const id = file && files.get(file);
			if (id) found.set(file, id);
		}
	}
	if (found.size === 0) return event;
	const images = Array.from(found, ([code_file, debug_id]) => ({
		type: 'sourcemap',
		code_file,
		debug_id
	}));
	return { ...event, debug_meta: { images } };
}
