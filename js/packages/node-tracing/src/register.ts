/**
 * `node --import @fita-sh/node-tracing/register app.js`: turns tracing on before the app. OpenTelemetry's ESM hook
 * goes in before the app's first import, so that http and Express, imported later, already come instrumented; it wraps
 * only the modules the instrumentations patch. `fita.init` is still the app's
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

import { instrumentedModules, startTracing } from './index.ts';

// The instrumentations first, and then the hook with only the modules they patch (`include`): an app module that
// changes its exports after loading (SvelteKit's hooks) must stay as the app wrote it.
startTracing();
const include = instrumentedModules();
if (supportsSyncHooks()) registerSync({ include });
else register('@opentelemetry/instrumentation/hook.mjs', import.meta.url, { data: { include } });
