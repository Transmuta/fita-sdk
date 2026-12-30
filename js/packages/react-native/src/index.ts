/**
 * `@fita-sh/react-native`: the Fita SDK for React Native, with the project's public key.
 *
 *   import { fita } from '@fita-sh/react-native'
 *   fita.init({ key: 'fita_br_pub_…', navigation: navigationRef })
 */

import { AppState } from 'react-native';

import { createClient } from './client.ts';
import NativeFita from './NativeFitaReactNative.ts';
import type { Fita } from './types.ts';

export type {
	Consent,
	Fields,
	Fita,
	Level,
	NavigationRef,
	Options,
	Replay,
	Route,
	SendItem,
	Traits
} from './types.ts';
export type { RedactOptions, RedactRule } from '../../shared/src/redact.ts';
export type { BatchOptions, Region } from '../../shared/src/options.ts';

/** The app's client. */
export const fita: Fita = createClient({ native: NativeFita, appState: AppState });
export default fita;
