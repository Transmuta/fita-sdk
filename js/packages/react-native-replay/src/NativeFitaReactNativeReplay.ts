/**
 * The spec of the native module, which React Native's codegen reads to generate the bindings with Java and Objective-C.
 * Outside Android and iOS there is no module, and nothing is recorded.
 */

import type { TurboModule } from 'react-native';
import { TurboModuleRegistry } from 'react-native';

export interface Spec extends TurboModule {
	/** `ignoreScreens`: screens never to record, by their names in Fita. */
	start(ignoreScreens: string[]): void;
	/** The visit it belongs to. Empty ids: the user did not consent, and nothing stays on the device. */
	visit(visitorId: string, sessionId: string, startedAt: number): void;
	/** An error of JavaScript's, for its place in the recording. */
	failed(message: string, where: string): void;
	/** Nothing is recorded from here on, until the app opens again. */
	off(): void;
}

const NativeReplay: Spec | null = TurboModuleRegistry.get<Spec>('FitaReactNativeReplay');
export default NativeReplay;
