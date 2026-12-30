/** The package's public types: the `init` options and what `fita` offers. */

import type { BatchOptions, Region } from '../../shared/src/options.ts';
import type { Traits } from '../../shared/src/person.ts';
import type { RedactOptions, RedactRule } from '../../shared/src/redact.ts';

export type Fields = Record<string, unknown>;
export type Level = 'debug' | 'info' | 'warn' | 'error';
export type { Device, PropertyValue, Traits } from '../../shared/src/person.ts';
export type SendItem = { type: 'log' | 'error' | 'event' | 'span'; data: Record<string, unknown> };
export type Consent = 'granted' | 'pending';

/** A React Navigation route: only the name matters. */
export type Route = { name: string };

/**
 * React Navigation's `ref` (`createNavigationContainerRef()` or `useNavigationContainerRef()`), or a
 * `useRef` that points to it. The package does not depend on React Navigation: it uses only these methods.
 */
export type NavigationRef =
	| {
			isReady?: () => boolean;
			getCurrentRoute?: () => Route | undefined;
			addListener?: (event: 'state', callback: () => void) => () => void;
	  }
	| { current: NavigationRef | null | undefined };

/** The session recording, from `@fita-sh/react-native-replay`: what `init` takes in `replay`. */
export type Replay = {
	/** Is its native half in this app? */
	readonly isHere: boolean;
	start(): void;
	/** Whose visit it is. `null`: without consent. */
	visit(of: { visitorId: string; sessionId: string; startedAt: number } | null): void;
	/** An error on its way to Fita, already redacted, and the place in the code. */
	failed(message: string, where: string): void;
	off(): void;
};

export type Options = {
	/** The project's **public** key (`fita_br_pub_…`). The secret one is rejected. */
	key: string;
	/** Another host to send to (a proxy of the app's own). HTTPS only; HTTP only for this machine. */
	host?: string | undefined;
	/** The environment: `production` by default. In `development`, it writes what it would send to the console, and sends nothing. */
	env?: string | undefined;
	/** The region (`br`, `us`, `de`). The key already carries its own, and the key's applies. */
	region?: Region | undefined;
	/** The batch: `{ intervalMs: 1000, maxItems: 100, maxBytes: 61440 }`. The maximums can only go down (what Fita takes at once from a public key). */
	batch?: BatchOptions | undefined;
	/** The minimum log level: `info` in production, `debug` outside it. */
	logLevel?: Level | undefined;
	/** The app's version, which tells you "this error came back in 2.14.1". Default: the installed app's version. */
	release?: string | undefined;
	/** The app's name in logs and errors. Default: the app's id (`com.shop.app`). */
	service?: string | undefined;
	/** React Navigation's `ref`: each route that appears becomes a screen view. */
	navigation?: NavigationRef | undefined;
	/** `pending` holds back Analytics until `fita.consent(true)`. `granted` by default. */
	consent?: Consent | undefined;
	/**
	 * The user's properties (`identify(id, { properties })`) that Fita keeps, shown on the person's page and usable in
	 * cohorts: a list of names (`['plan', 'country']`). The others only decide flags. None by default.
	 */
	keepProperties?: string[] | undefined;
	/** What is sent from the console: `warn` (warnings and errors, the default), `all` or `false`. */
	console?: 'warn' | 'all' | false | undefined;
	/** Sends the app's unhandled JavaScript errors and promises rejected without a `catch`. On by default. */
	captureUncaught?: boolean | undefined;
	/** Catches crashes in native code (Java, Kotlin, Objective-C, Swift) through Fita's native SDKs. On by default. */
	nativeCrashes?: boolean | undefined;
	/** Where the `traceparent` goes: the host of the app's API (subdomains included), the start of the URL or a regular expression. Empty by default. */
	tracePropagationTargets?: (string | RegExp)[] | undefined;
	/**
	 * `false` turns off device traces (the start, the screens and the requests) in this app. Without it, they are turned on, and
	 * their fraction chosen, in Fita (off by default). The `traceparent` goes to the targets either way.
	 */
	traces?: boolean | undefined;
	/**
	 * The session recording: `replay: replay()`, from `@fita-sh/react-native-replay` (Android and iOS). It is turned
	 * on, and its fraction chosen, in Fita (off by default); without this, it is not in the app.
	 */
	replay?: Replay | false | undefined;
	/** What to hide besides what is hidden by default, or what to let through. */
	redact?: RedactRule[] | RedactOptions | undefined;
	/**
	 * The burst cap on logs: at most `max` logs per `periodMs`, so a loop that logs without stopping doesn't spend the
	 * plan. Logs at `warn` and above count apart. `false` turns it off. Default: `{ max: 10000, periodMs: 5000 }`.
	 */
	burst?: { max?: number; periodMs?: number } | false | undefined;
	/**
	 * Errors never sent, by a text or a regular expression found in the message or in `Type: message`, as in Sentry:
	 * `ignoreErrors: ['Network request failed', /^AbortError/]`.
	 */
	ignoreErrors?: (string | RegExp)[] | undefined;
	/** Receives each item and returns it changed, or `null` not to send it. Redaction runs afterwards. */
	beforeSend?: ((item: SendItem) => SendItem | null) | undefined;
	/** `false` turns everything off without removing the calls from the code. */
	enabled?: boolean | undefined;
};

/** Contract 1 in React Native. */
export interface Fita {
	init(options: Options): void;
	debug(message: string, fields?: Fields | Error): void;
	info(message: string, fields?: Fields | Error): void;
	warn(message: string, fields?: Fields | Error): void;
	error(message: string, fields?: Fields | Error): void;
	captureError(error: unknown, fields?: Fields): string | undefined;
	identify(id: string | number, traits?: Traits): void;
	track(event: string, properties?: Fields): void;
	/** The screen view, for whatever does not go through React Navigation. */
	screen(name: string): void;
	flag(name: string, fallback: boolean): boolean;
	variant(name: string, fallback: string): string;
	ready(timeoutMs?: number): Promise<boolean>;
	consent(granted: boolean): void;
	flush(timeoutMs?: number): Promise<boolean>;
	close(timeoutMs?: number): Promise<boolean>;
}

/** React Native's `AppState`: only what the SDK uses. */
export type AppStateLike = {
	currentState?: string | null;
	addEventListener(type: 'change', listener: (state: string) => void): { remove(): void };
};
