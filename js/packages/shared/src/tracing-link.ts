/**
 * The link between `@fita-sh/node` and `@fita-sh/node-tracing`. Neither imports the other: each one registers itself
 * under a global symbol, and this is the shape of what is registered. The two packages may be at different versions
 * in the app, so what was added later is optional, and the caller guards every call.
 */

import type { Target } from './targets.ts';

/** Where the tracing package puts the `TracingBridge`. */
export const TRACING: unique symbol = Symbol.for('fita.sh/node-tracing') as never;
/** Where the main package puts the `SpanSink`. */
export const SINK: unique symbol = Symbol.for('fita.sh/node') as never;
/** Tracing already turned on by `startTracing`, so a second `register` doesn't turn on another. */
export const STARTED: unique symbol = Symbol.for('fita.sh/node-tracing/started') as never;

/** The active span, as logs and errors refer to it. */
export type SpanRef = { traceId: string; spanId: string };

/** What the tracing package offers the main one. */
export type TracingBridge = {
	current(): SpanRef | undefined;
	onFlag(name: string, variant: string): void;
	onUser(id: string): void;
	onError(error: unknown): void;
	/** runs `fn` outside tracing: the SDK's own requests don't become spans (nor an endless loop) */
	suppress<T>(fn: () => T): T;
	/** hands over the spans still in OpenTelemetry's batch */
	flush?(): Promise<void>;
	/** runs `fn` inside a new active span named `name`, ended when `fn` (or its promise) ends; added in 0.3 */
	span?<T>(name: string, fn: () => T, attributes?: Record<string, string | number | boolean>): T;
};

/** What the main package offers the tracing one: the send queue, redaction and which service this is. */
export type SpanSink = {
	sendSpans(resourceSpans: Record<string, unknown>): void;
	clean(attributes: Record<string, unknown>): Record<string, unknown>;
	resource(): { service: string; env: string; release: string | undefined };
	/** The sampling rate from `init` (or from `FITA_SAMPLE_RATE`), when there is one. */
	sampleRate?(): number | undefined;
	/** The paths whose requests don't become traces (contract/routine.json); added in 0.3. */
	ignoredPaths?(): readonly string[];
	/** Whether a GET to a static file becomes no trace (contract/static-assets.json); added in 0.3. */
	ignoresStaticAssets?(): boolean;
	/** The app asked for the whole path of each URL (`breadcrumbs: { fullPaths: true }`); added in 0.3. */
	fullPaths?(): boolean;
	/** Where the `traceparent` goes in outgoing calls (`tracePropagationTargets`); added in 0.3. */
	propagationTargets?(): readonly Target[];
	/** Warns on the console, at most once a minute for each topic. */
	warn?(topic: string, message: string): void;
};

type Registry = {
	[TRACING]?: TracingBridge;
	[SINK]?: SpanSink;
	[STARTED]?: unknown;
};

/** `globalThis`, through the symbols of the link. */
export const registry: Registry = globalThis as Registry;
