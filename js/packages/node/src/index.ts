/**
 * `@fita-sh/node`: Fita's SDK for Node.
 *
 *   import { fita } from '@fita-sh/node'
 *   fita.init({ service: 'checkout' }) // the key comes from FITA_KEY
 */

import type { Fita } from './types.ts';
import { createClient } from './client.ts';
import { VERSION } from './version.ts';

export { toHtmlJson } from './html.ts';

export type {
	Device,
	Fields,
	Fita,
	Level,
	Options,
	PropertyValue,
	SendItem,
	Traits
} from './types.ts';
export type { Labels, MetricOptions, MetricsMode, MetricType } from './metrics.ts';
export type { RedactOptions, RedactRule } from '../../shared/src/redact.ts';
export type { BatchOptions, Region } from '../../shared/src/options.ts';

/**
 * The process's client: one, even when a bundler puts a copy of this package in each of its files. Next does, and
 * the copy its routes got was never turned on: the one in `instrumentation.ts` was. Each version has its own, so
 * two versions in the same app don't mix.
 */
const CLIENT = Symbol.for(`fita.sh/node/client@${VERSION}`);
const shared = globalThis as { [CLIENT]?: Fita };
export const fita: Fita = (shared[CLIENT] ??= createClient());
export default fita;
