/**
 * The device, through the native module: what is stored on it and the random numbers. A defect in the module becomes a
 * warning and an empty answer, and never reaches the app.
 */

import type { Guard } from '../../shared/src/guard.ts';
import { attempt, messageOf } from '../../shared/src/safe.ts';
import type { NativeFita } from './native.ts';

/** How many random bytes to ask for at once: each call to the native side has a cost. */
const POOL_BYTES = 256;

export type Device = {
	/** Calls the native side; if it fails, `fallback`. */
	call<T>(fallback: T, fn: (native: NativeFita) => T): T;
	/** The value stored in `name`, or `null`. */
	read(name: string): unknown;
	/** Stores `value` in `name`, right away. Returns whether it worked: the disk may be full. */
	write(name: string, value: unknown): boolean;
	remove(name: string): boolean;
	/** `length` hexadecimal letters from the system's generator: Hermes has no `crypto.getRandomValues`. */
	hex(length: number): string;
	/** A random id of 22 lowercase letters and numbers, as on Android and iOS. */
	randomId(): string;
};

export function createDevice(native: NativeFita, guard: Guard): Device {
	let pool = '';

	function call<T>(fallback: T, fn: (native: NativeFita) => T): T {
		try {
			return fn(native);
		} catch (error) {
			guard.warn('native', `the native module failed, the app carries on: ${messageOf(error)}`);
			return fallback;
		}
	}

	function hex(length: number): string {
		if (pool.length < length) {
			const more = call('', (n) => n.random(POOL_BYTES));
			if (/^[0-9a-f]+$/.test(more)) pool += more;
			if (pool.length < length) throw new Error('no random bytes from the device');
		}
		const value = pool.slice(0, length);
		pool = pool.slice(length);
		return value;
	}

	return {
		call,
		hex,
		read(name) {
			const text = call<string | null>(null, (n) => n.read(name));
			return attempt<unknown>(() => JSON.parse(text ?? 'null'), null);
		},
		write: (name, value) => call(false, (n) => n.write(name, JSON.stringify(value))),
		remove: (name) => call(false, (n) => n.remove(name)),
		randomId() {
			const alphabet = 'abcdefghijklmnopqrstuvwxyz0123456789';
			return hex(44).replace(/../g, (byte) => alphabet[parseInt(byte, 16) % 36]!);
		}
	};
}
