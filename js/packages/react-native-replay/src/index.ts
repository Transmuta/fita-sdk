/**
 * `@fita-sh/react-native-replay`: the session recording of the Fita SDK for React Native, on Android and iOS.
 *
 *   import { fita } from '@fita-sh/react-native'
 *   import { replay } from '@fita-sh/react-native-replay'
 *   fita.init({ key: 'fita_br_pub_…', replay: replay() })
 *
 * What turns it on is the choice made in Fita, where it starts off. The code can only leave screens out.
 */

import { Platform } from 'react-native';

import native from './NativeFitaReactNativeReplay.ts';

export type ReplayOptions = {
	/**
	 * Screens never to record, besides the ones chosen in Fita, by their names there: `['/Pin', '/account/*']`. In React
	 * Navigation, the name is the route's, with a slash in front.
	 */
	ignoreScreens?: string[] | undefined;
};

/** What `fita.init` takes in `replay`. The SDK calls it; the app only creates it. */
export type Replay = {
	/** Is its native half in this app? */
	readonly isHere: boolean;
	start(): void;
	/** `null`: without consent. */
	visit(of: { visitorId: string; sessionId: string; startedAt: number } | null): void;
	failed(message: string, where: string): void;
	off(): void;
};

export function replay(options: ReplayOptions = {}): Replay {
	if (!native && (Platform.OS === 'android' || Platform.OS === 'ios'))
		console.warn(
			'[fita] the session recording is not in the app: build it again after installing @fita-sh/react-native-replay.'
		);
	const { ignoreScreens } = options;
	const names = Array.isArray(ignoreScreens)
		? ignoreScreens.filter((name) => typeof name === 'string')
		: [];
	return {
		isHere: native !== null,
		start: () => native?.start(names),
		visit: (of) => native?.visit(of?.visitorId ?? '', of?.sessionId ?? '', of?.startedAt ?? 0),
		failed: (message, where) => native?.failed(message, where),
		off: () => native?.off()
	};
}
