/**
 * `node --import @fita-sh/node/register index.js`: turns the SDK on before the app, reading everything from the
 * environment (`FITA_KEY`, `FITA_SERVICE`, `FITA_ENV`, `FITA_RELEASE`).
 *
 * With `@fita-sh/node-tracing` installed in the app, it also turns tracing on, before the app loads http and the
 * database: a single `--import` is enough. Without it, nothing changes, and this package still has no dependencies.
 */

import { createRequire } from 'node:module';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

import { fita } from './index.ts';

const STARTED = Symbol.for('fita.sh/node-tracing/started');
const TRACING = '@fita-sh/node-tracing/register';

/** The tracing package's `register`, found the way the app would find it (and, without the app, from here). */
function tracingRegister(): string | undefined {
	for (const from of [join(process.cwd(), 'package.json'), import.meta.url]) {
		try {
			return createRequire(from).resolve(TRACING);
		} catch {
			// not installed on this side: try the next
		}
	}
	return undefined;
}

const registry = globalThis as unknown as Record<symbol, unknown>;
if (process.env['FITA_ENABLED']?.trim() !== 'false' && !registry[STARTED]) {
	const path = tracingRegister();
	if (path) {
		try {
			await import(pathToFileURL(path).href);
		} catch (error) {
			process.stderr.write(
				`[fita] tracing did not turn on, and the rest carries on: ${error instanceof Error ? error.message : String(error)}\n`
			);
		}
	}
}

fita.init();
