/**
 * `node --import @fita-sh/node-tracing/register app.js`: turns tracing on before the app. OpenTelemetry's ESM hook
 * goes in first, so that http and Express, imported later, already come instrumented. `fita.init` is still the app's
 * (or `@fita-sh/node/register`'s).
 *
 * Where Node already runs the synchronous hook (`module.registerHooks`, from 22.22.3, 24.11.1, 25.1 and 26), that is
 * the one used: `module.register` is deprecated in Node 26 and would write a warning in the user's app. In older
 * versions, `module.register` stays, and there it warns about nothing.
 */

import { register } from 'node:module';

import {
	register as registerSync,
	supportsSyncHooks
} from 'import-in-the-middle/register-hooks.mjs';

import { startTracing } from './index.ts';

if (supportsSyncHooks()) registerSync();
else register('@opentelemetry/instrumentation/hook.mjs', import.meta.url);
startTracing();
