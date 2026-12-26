/** The package's public types: the `init` options and what `fita` offers. */

import type { BatchOptions, Region } from '../../shared/src/options.ts';
import type { Traits } from '../../shared/src/person.ts';
import type { RedactOptions, RedactRule } from '../../shared/src/redact.ts';
import type { Settings } from './settings.ts';

export type Fields = Record<string, unknown>;
export type Level = 'debug' | 'info' | 'warn' | 'error';
export type { Device, PropertyValue, Traits } from '../../shared/src/person.ts';
export type SendItem = { type: 'log' | 'error' | 'event' | 'span'; data: Record<string, unknown> };
export type Consent = 'granted' | 'pending';

/** Session replay, from `@fita-sh/browser-replay` (`replay()`): this package imports nothing from it. */
export type ReplayIntegration = {
	readonly name: 'replay';
	start(context: {
		key: string;
		host: string;
		env: string;
		visit: { sessionId: string; visitorId: string; startedAt: number; isNew: boolean };
		personId: string | null;
		/** What was chosen in Fita; it wins over the options in the code, which apply without it. */
		settings?: Settings['replay'] | undefined;
		/** The site's `redact` option: what disappears from the log also disappears from the recording. */
		redact?: Options['redact'];
		warn(message: string, error?: unknown): void;
	}): {
		identify(personId: string): void;
		navigate(): void;
		/** An error the recording does not hear by itself (the one from `captureError`). */
		error?(message: string): void;
		stop(discard: boolean): void;
		flush(): void;
	} | null;
};

export type Options = {
	/** The project's **public** key (`fita_br_pub_…`). The secret one is rejected. */
	key: string;
	/** Another host to send to (a proxy on the site's own domain, against ad blockers). HTTPS only, except for localhost. */
	host?: string | undefined;
	/** The environment: `production` by default. In `development`, it writes what it would send to the console, and sends nothing. */
	env?: string | undefined;
	/** The region (`br`, `us`, `de`). The key already carries its own, and the key's applies. */
	region?: Region | undefined;
	/** The batch: `{ intervalMs: 1000, maxItems: 100, maxBytes: 61440 }`. The maximums can only go down (the browser carries up to 64 KB as the page goes away). */
	batch?: BatchOptions | undefined;
	/** The minimum log level: `info` in production, `debug` outside it. */
	logLevel?: Level | undefined;
	/** The fraction of visits that go to Analytics (`0.5` = half). `1` by default. Errors and logs are always sent. */
	sessionSampleRate?: number | undefined;
	/** Measures the page's Web Vitals (LCP, INP, CLS, TTFB, FCP). On by default. */
	vitals?: boolean | undefined;
	/** Keeps the last 100 steps (pages, clicks, console, requests) to send along with the error. On by default. */
	breadcrumbs?: boolean | undefined;
	/** The site's version, which tells you "this error came back in 2.14.1". */
	release?: string | undefined;
	/** The site's name in logs and errors: `browser` by default. */
	service?: string | undefined;
	/** `pending` holds back Analytics until `fita.consent(true)`. `granted` by default. */
	consent?: Consent | undefined;
	/**
	 * The flags the server already decided for this user (`fita.getBrowserFlags()` in `@fita-sh/node`),
	 * so the first paint has the right variant. They apply until Fita's answer arrives, which replaces them.
	 */
	bootstrap?: { flags?: Record<string, { variant: string; value?: string }> } | undefined;
	/**
	 * The user's properties (`identify(id, { properties })`) that Fita keeps, shown on the person's page and usable in
	 * cohorts: a list of names (`['plan', 'country']`). The others only decide flags. None by default.
	 */
	keepProperties?: string[] | undefined;
	/** What is sent from the console: `warn` (warnings and errors, the default), `all` or `false`. */
	console?: 'warn' | 'all' | false | undefined;
	/** Sends the site's unhandled errors. On by default. */
	captureUncaught?: boolean | undefined;
	/** Counts page views, also on SPA navigation. On by default. */
	pageviews?: boolean | undefined;
	/** Where the `traceparent` goes, besides the site itself (URL prefixes or regular expressions). */
	tracePropagationTargets?: (string | RegExp)[] | undefined;
	/**
	 * `false` turns off browser traces on this site. Without it, they are turned on, and their fraction
	 * chosen, in Fita (off by default). The `traceparent` is always sent.
	 */
	traces?: boolean | undefined;
	/** What to hide besides what is hidden by default, or what to let through, as on the server. */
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
	/** Receives each item and returns it changed, or `null` not to send it. */
	beforeSend?: ((item: SendItem) => SendItem | null) | undefined;
	/** Session replay: `replay({ sampleRate: 0.1 })`, from `@fita-sh/browser-replay`. Off without it. */
	replay?: ReplayIntegration | undefined;
	/** `false` turns everything off without removing the calls from the code. */
	enabled?: boolean | undefined;
};

/** Contract 1 in the browser. */
export interface Fita {
	init(options: Options): void;
	debug(message: string, fields?: Fields | Error): void;
	info(message: string, fields?: Fields | Error): void;
	warn(message: string, fields?: Fields | Error): void;
	error(message: string, fields?: Fields | Error): void;
	captureError(error: unknown, fields?: Fields): string | undefined;
	identify(id: string | number, traits?: Traits): void;
	track(event: string, properties?: Fields): void;
	flag(name: string, fallback: boolean): boolean;
	variant(name: string, fallback: string): string;
	ready(timeoutMs?: number): Promise<boolean>;
	consent(granted: boolean): void;
	flush(timeoutMs?: number): Promise<boolean>;
	close(timeoutMs?: number): Promise<boolean>;
}
