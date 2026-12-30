/**
 * The spec of Fita's native module, which React Native's codegen reads to generate the binding with Java and
 * Objective-C++ (the New Architecture, TurboModules). The methods that return a value are synchronous: the
 * error that brings the app down has to be on disk before the app closes, and a flag answers right away.
 * Sending is asynchronous, off the JavaScript thread. What each one does is in `native.ts`.
 */

import type { TurboModule } from 'react-native';
import { TurboModuleRegistry } from 'react-native';

export interface Spec extends TurboModule {
	read(name: string): string | null;
	write(name: string, text: string): boolean;
	remove(name: string): boolean;
	info(): string;
	random(bytes: number): string;
	startNative(options: string): boolean;
	identify(personId: string): void;
	setContext(context: string): void;
	send(url: string, headers: string, body: string, maxResponseBytes: number): Promise<string>;
	close(): void;
	nextStart(): Promise<string>;
}

const NativeFita: Spec | null = TurboModuleRegistry.get<Spec>('FitaReactNative');
export default NativeFita;
