/**
 * The part of `react-native` the package uses, for the types and the build without installing React Native
 * here. In the app, its own React Native applies (peer dependency).
 */
declare module 'react-native' {
	export interface TurboModule {
		getConstants?(): object;
	}
	export const TurboModuleRegistry: {
		get<T extends TurboModule>(name: string): T | null;
	};
	export const AppState: {
		currentState: string | null;
		addEventListener(type: 'change', listener: (state: string) => void): { remove(): void };
	};
}
