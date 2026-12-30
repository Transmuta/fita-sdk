/**
 * What the SDK asks of the device, through Fita's native module (`FitaReactNative`, a TurboModule):
 *
 *   - **storage:** small files in a folder of the SDK, outside backups (the device id, the visit, the flags
 *     and the offline queue). Writing is synchronous: the error that brings the app down has to be on disk
 *     before the app closes;
 *   - **sending:** through the system's HTTP stack, off the JavaScript thread, without following redirects
 *     (React Native's `fetch` follows them, and the key would go along to another address) and only to the
 *     host given in `init`;
 *   - **the device:** the app's name and version, the system, when the process was born (the startup time)
 *     and random bytes from the system's generator (Hermes has no `crypto.getRandomValues`);
 *   - **the app's start:** how long it took to open, for the device traces;
 *   - **native crashes:** the Android SDK (`sh.fita:fita-android`) and the iOS one (`Fita`) inside the
 *     module, on only for crashes and app hangs, without Analytics of their own.
 */

export interface NativeFita {
	/** The file `name` in the SDK's folder, or `null`. */
	read(name: string): string | null;
	/** Writes the whole file `name` (to a temporary one, then swaps), right away. `true` if it was written. */
	write(name: string, text: string): boolean;
	/** Deletes the file `name`. */
	remove(name: string): boolean;
	/** The device, as JSON (`DeviceInfo`). */
	info(): string;
	/** `bytes` random bytes from the system's generator, in hexadecimal. */
	random(bytes: number): string;
	/**
	 * Tells the module which host `send` may go to, and starts the native SDK for crashes (`NativeOptions`, as
	 * JSON). `true` if it started. Without this call, nothing is sent.
	 */
	startNative(options: string): boolean;
	/** The user, so that a native crash goes out with them. */
	identify(id: string): void;
	/** The variants already read and the screen, as JSON, so that a native crash goes out with them. */
	setContext(context: string): void;
	/**
	 * A `POST` to `url` (only under the host given to `startNative`), with the headers as JSON and the body.
	 * Returns `{ status, body, retryAfter }` as JSON; offline, `status` is 0.
	 */
	send(url: string, headers: string, body: string, maxResponseBytes: number): Promise<string>;
	/** Turns the native SDK off. */
	close(): void;
	/**
	 * The next start of the app that ends (`NativeStart`, as JSON): the native side sees it from before JavaScript, and
	 * throws away the one that ends with nobody waiting here. It is not in an app built before this method existed, which
	 * may get a newer JavaScript over the air.
	 */
	nextStart?: () => Promise<string>;
}

export type DeviceInfo = {
	/** The app's id (`com.shop.app`), which is the default `service`. */
	app?: string;
	/** The app's version, which is the default `release`. */
	version?: string;
	/** `android` or `ios`. */
	os?: string;
	/** When the process was born, in ms since 1970, or 0. */
	processStart?: number;
	/** `true` only the first time JavaScript starts the SDK in this process. */
	firstStart?: boolean;
	/** The system, the device and the app, for the error's `contexts`. */
	contexts?: Record<string, unknown>;
};

/** `at`: when it began, in ms since 1970. */
export type NativeStart = { start?: unknown; at?: unknown; ms?: unknown };

export type NativeOptions = {
	/** The public key, or empty so that native crashes stay off (`nativeCrashes: false`). */
	key: string;
	/** `false`: the native SDK is on only for the session recording. */
	crashes?: false;
	host: string;
	env: string;
	service: string;
	release?: string | undefined;
};

export type NativeResponse = { status: number; body?: string; retryAfter?: string };

/** The JSON that came from the native side, or `fallback` if it is not an object. */
export function parseObject<T extends object>(text: unknown, fallback: T): T {
	if (typeof text !== 'string') return fallback;
	try {
		const value = JSON.parse(text) as unknown;
		return value && typeof value === 'object' && !Array.isArray(value) ? (value as T) : fallback;
	} catch {
		return fallback;
	}
}
