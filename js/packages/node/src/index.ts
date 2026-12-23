/**
 * `@fita-sh/node`: Fita's SDK for Node.
 *
 *   import { fita } from '@fita-sh/node'
 *   fita.init({ service: 'checkout' }) // the key comes from FITA_KEY
 */

import type { Fita } from './types.ts';
import { createClient } from './client.ts';

export { toHtmlJson } from './html.ts';

export type { Fields, Fita, Level, Options, SendItem, Traits } from './types.ts';
export type { Labels, MetricOptions, MetricsMode, MetricType } from './metrics.ts';
export type { RedactOptions, RedactRule } from '../../shared/src/redact.ts';
export type { BatchOptions, Region } from '../../shared/src/options.ts';

/** The process's client. */
export const fita: Fita = createClient();
export default fita;
