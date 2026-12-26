/**
 * What the package promises to whoever uses it: the `init` options and the `fita` calls (contract 1,
 * https://fita.sh/docs/sdk). The published `.d.ts` come from here: changing a type is changing the API.
 */

import type { BatchOptions, Region } from '../../shared/src/options.ts';
import type { RedactOptions, RedactRule } from '../../shared/src/redact.ts';
import type { Traits } from '../../shared/src/person.ts';
import type { Labels, MetricOptions, MetricsMode } from './metrics.ts';

export type Level = 'debug' | 'info' | 'warn' | 'error';
export type Fields = Record<string, unknown>;
export type { Device, PropertyValue, Traits } from '../../shared/src/person.ts';

/** What `beforeSend` receives: a log, an error (the Sentry event) or an Analytics event. */
export type SendItem = { type: 'log' | 'error' | 'event'; data: Record<string, unknown> };

export type Options = {
	/** The project's secret key (`fita_br_sec_…`). Without it, reads `FITA_KEY`. */
	key?: string | undefined;
	/** The service name. Without it, `FITA_SERVICE`, `OTEL_SERVICE_NAME`, the `name` in `package.json` or `node`. */
	service?: string | undefined;
	/** The environment: `production` by default. In `development`, writes to the console and doesn't send. */
	env?: string | undefined;
	/** The app's release. Without it, `FITA_RELEASE` or the commit the deploy platform reports. */
	release?: string | undefined;
	/** Another ingest host (a proxy or collector). HTTPS only, except `localhost`. */
	host?: string | undefined;
	/**
	 * The region (`br`, `us`, `de`). Hardly ever needed: the key already says its own, and the key's is the one used
	 * (data doesn't move between regions). Without `host`, requests go to `https://in-<region>.fita.sh`.
	 */
	region?: Region | undefined;
	/**
	 * The batch: `{ intervalMs: 1000, maxItems: 500, maxBytes: 1048576 }`, whichever comes first. The maximums can
	 * only be lowered.
	 */
	batch?: BatchOptions | undefined;
	/**
	 * The fraction of requests that become traces (`0.1` = 10%), with `@fita-sh/node-tracing`. A request with an
	 * error becomes a whole trace even when not sampled. `FITA_SAMPLE_RATE` wins over this, and this wins over the
	 * tracing package's option.
	 */
	sampleRate?: number | undefined;
	/**
	 * Which addresses get the `traceparent` in the app's outgoing calls, with `@fita-sh/node-tracing`, so the service
	 * there continues the trace: an exact host (`'api.example.com'`, `'localhost:3001'`), the subdomains of one
	 * (`'*.example.com'`), the beginning of a URL (`'https://api.example.com/v2'`), a regular expression over the URL,
	 * or `'*'`, all of them. None by default: name your own services, and the trace's id stays out of the others.
	 * `FITA_TRACE_PROPAGATION_TARGETS` (separated by commas) wins over this.
	 */
	tracePropagationTargets?: (string | RegExp)[] | undefined;
	/** The minimum log level: `info` in production, `debug` elsewhere. */
	logLevel?: Level | undefined;
	/**
	 * Metrics: `all` (the default) sends those from `fita.metric`, those of the process (memory, CPU, event loop, GC)
	 * and the request duration; `app`, only those from `fita.metric`; `off`, none. `FITA_METRICS` wins over this. One
	 * point per series goes out every minute, and they count towards the plan's GB.
	 */
	metrics?: MetricsMode | boolean | undefined;
	/**
	 * More paths whose requests become neither a trace nor a point of the request duration, besides the health probes
	 * and the metrics scrape (`/health`, `/healthz`, `/ready`, `/readyz`, `/livez`, `/metrics`), which are
	 * always left out. A path covers the ones under it. `FITA_IGNORE_PATHS` (separated by commas) adds to this.
	 */
	ignorePaths?: string[] | undefined;
	/**
	 * Keeps the routine nobody is behind: the requests to the paths above become traces and request metrics again.
	 * `FITA_TRACE_ROUTINE=true` wins over this.
	 */
	traceRoutine?: boolean | undefined;
	/**
	 * A GET to the site's static files (a script, a style, a font, an image, `robots.txt`) or to a framework's build
	 * (`/_app/immutable/`, `/_next/static/`, `/_nuxt/`) becomes neither a trace nor a point of the request duration,
	 * as in Sentry's `ignoreStaticAssets`. On by default; `false` keeps them. `FITA_IGNORE_STATIC_ASSETS` wins over this.
	 */
	ignoreStaticAssets?: boolean | undefined;
	/**
	 * The burst cap on logs: at most `max` logs per `periodMs`, so a loop that logs without stopping doesn't spend the
	 * plan's GB. The ones over it are dropped, and a warn log says how many. `{ max: 10000, periodMs: 5000 }` by
	 * default (Logtail's); `false` turns it off.
	 */
	burst?: { max?: number; periodMs?: number } | false | undefined;
	/** Sends what the app writes with `console.*`. On by default. */
	console?: boolean | undefined;
	/**
	 * Sends unhandled errors (`uncaughtException` and `unhandledRejection`) and lets the process do what Node would
	 * do without the SDK: exit with 1, or carry on, if the app has its own listener. On by default.
	 */
	captureUncaught?: boolean | undefined;
	/** On exit (end of the process, `SIGTERM`, `SIGINT`), waits up to 2 s to send what is left. */
	flushOnExit?: boolean | undefined;
	/**
	 * What to hide besides what is hidden by default (password, token, `authorization`, cookie, CPF, CNPJ, card…): a
	 * list of extra fields, or `{ fields, allow, patterns }` to also let an exact name through, with its value in the
	 * clear, or turn off the search for documents and cards in text.
	 */
	redact?: RedactRule[] | RedactOptions | undefined;
	/** Receives each item and returns it changed, or `null` not to send it. */
	beforeSend?: ((item: SendItem) => SendItem | null) | undefined;
	/** `false` turns everything off (for tests) without removing the calls from the code. */
	enabled?: boolean | undefined;
	/**
	 * Errors never sent, as in Sentry: a text matches when it appears in the message or in `Type: message`, and a
	 * regular expression when it finds itself in either (`['ECONNRESET', /^AbortError:/]`).
	 */
	ignoreErrors?: (string | RegExp)[] | undefined;
	/**
	 * The last 50 steps of the request (its logs and outgoing HTTP requests) go with its error. They are kept per
	 * request, never for the whole process. On by default. A request's URL goes without the query, and its path
	 * without what can be a secret (a webhook or bot path, a token, an e-mail, an id); `{ fullPaths: true }` keeps the
	 * path whole.
	 */
	breadcrumbs?: boolean | { fullPaths?: boolean | undefined } | undefined;
	/**
	 * The user's properties (`identify(id, { properties })`) that Fita keeps, shown on the person's page and usable in
	 * cohorts: a list of names (`['plan', 'country']`). The others only decide flags. None by default.
	 */
	keepProperties?: string[] | undefined;
	/** The maximum size of the in-memory queue, in bytes: 10 MB by default. */
	bufferBytes?: number | undefined;
	/** How often to fetch the flag rules, in ms: 30 s by default, from 1 s to 1 h. */
	flagsIntervalMs?: number | undefined;
};

/** Contract 1 on Node (https://fita.sh/docs/sdk, "The calls"). No call throws in the app. */
export interface Fita {
	/**
	 * Turns the SDK on. The environment variables (`FITA_KEY`, `FITA_SERVICE`, `FITA_ENV`, `FITA_RELEASE`) win over
	 * the code.
	 */
	init(options?: Options): void;
	/** A detail log: outside the `production` environment, or with `logLevel` set to `debug`. */
	debug(message: string, fields?: Fields | Error): void;
	/** A log of what happened, with the fields that help find it (`{ order: 88231 }`). */
	info(message: string, fields?: Fields | Error): void;
	/** A log of something that shouldn't have happened, though the app carried on. */
	warn(message: string, fields?: Fields | Error): void;
	/** A log of what went wrong. The error itself, with its stack, goes through `captureError`. */
	error(message: string, fields?: Fields | Error): void;
	/** Sends an error. Returns the event id (the same one Fita shows), or `undefined`. */
	captureError(error: unknown, fields?: Fields): string | undefined;
	/**
	 * Says who the user is, for Analytics. Inside a `withUser` for the same user, the email, the company and the
	 * properties also apply to flags. The properties are not kept in Fita, except those in `keepProperties`.
	 */
	identify(id: string | number, traits?: Traits): void;
	/** A custom event. The `revenue` property, in BRL, becomes revenue. */
	track(event: string, properties?: Fields): void;
	/**
	 * A number from the app (the size of the queue, the orders placed, how long the charge took). Adds up in the
	 * process and goes out every minute, one point per combination of `labels`: calling it on every request is cheap,
	 * but what changes on each one (the order id) can't be a label.
	 */
	metric(name: string, value: number, labels?: Labels, options?: MetricOptions): void;
	/** On/off. Answers at once, with the rules in memory; without them, the `fallback`. */
	flag(name: string, fallback: boolean): boolean;
	/** The variant (`variants`) or the configuration value (`config`). Without the rules, the `fallback`. */
	variant(name: string, fallback: string): string;
	/** Runs `fn` as user `id`: the flags, logs, errors and events inside carry that user. */
	withUser<T>(id: string | number, fn: () => T): T;
	/**
	 * The same, saying who the user is for the flags of this request: `{ email, company, properties: { plan: 'pro' } }`.
	 * Sends nothing to Analytics (that is `identify`).
	 */
	withUser<T>(id: string | number, traits: Traits, fn: () => T): T;
	/**
	 * Runs `fn` with `fields` on every log and error inside (Sentry's tags and context): `{ tenant: 'acme' }`. Nested
	 * ones add up, the inner ones win, and a log's own fields win over all.
	 */
	withFields<T>(fields: Fields, fn: () => T): T;
	/**
	 * Times `fn` as a span named `name`, inside the request's trace, with `@fita-sh/node-tracing` on; without it, only
	 * runs `fn`. Returns what `fn` returns (or its promise), and lets its error through.
	 */
	span<T>(name: string, fn: () => T, attributes?: Record<string, string | number | boolean>): T;
	/**
	 * Says a job ran (`status` `ok`) or failed (`error`), to the heartbeat with this slug in Monitors, through the
	 * Sentry check-in. The heartbeat must accept the Sentry check-in (an option in it, off by default).
	 */
	heartbeat(slug: string, status?: 'ok' | 'error', options?: { durationMs?: number }): void;
	/** Runs the job and says how it went to the heartbeat `slug`, with the duration. Returns what `fn` returns. */
	withHeartbeat<T>(slug: string, fn: () => T): T;
	/**
	 * Every flag decided for the request's user, for the server's own use. Counts no exposure. Never put it in the
	 * page: it carries the flags meant only for the server; the page takes `getBrowserFlags()`.
	 */
	getAllFlags(): Record<string, { variant: string; value: string }>;
	/**
	 * The flags Fita marks for the browser, decided for the request's user, in the shape the browser's `bootstrap`
	 * takes, so the page's first paint has the right variant. Counts no exposure: the browser counts it when the page
	 * reads the flag. Against a Fita that doesn't say which flags are for the browser, none. In the page's HTML, write
	 * it with `toHtmlJson`, never with `JSON.stringify` alone.
	 */
	getBrowserFlags(): Record<string, { variant: string; value: string }>;
	/** Waits for the flag rules for up to `timeoutMs` (1 s). Never fails: `true` if they arrived. */
	ready(timeoutMs?: number): Promise<boolean>;
	/** Sends what is in the queue and waits up to `timeoutMs` (2 s). `true` if everything was sent. */
	flush(timeoutMs?: number): Promise<boolean>;
	/** `flush`, then turns off: after it, nothing else is sent. */
	close(timeoutMs?: number): Promise<boolean>;
}
