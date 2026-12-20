/**
 * `@fita-sh/browser`: the Fita SDK for the browser, with the project's public key.
 *
 *   import { fita } from '@fita-sh/browser'
 *   fita.init({ key: 'fita_br_pub_…' })
 */

import { createClient } from './client.ts';
import type { Fita } from './types.ts';

export type {
	Consent,
	Fields,
	Fita,
	Level,
	Options,
	ReplayIntegration,
	SendItem,
	Traits
} from './types.ts';
export type { RedactOptions, RedactRule } from '../../shared/src/redact.ts';
export type { BatchOptions, Region } from '../../shared/src/options.ts';

/** The page's client. */
export const fita: Fita = createClient();
export default fita;
