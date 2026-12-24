/**
 * `@fita-sh/node-tracing`: traces for Fita's Node.js SDK, through OpenTelemetry.
 *
 *   node --import @fita-sh/node-tracing/register app.js
 *
 * Each incoming request (http, Express) and each outgoing call (http, fetch) becomes a span. Inside it,
 * `@fita-sh/node` connects the rest: logs and errors carry the `trace_id`, and the request's span carries the user
 * from `withUser` (`enduser.id`) and the variant of each flag that was read (`flag.<name>`), which is what lets
 * Fita compare errors and slowness by variant.
 *
 * The two packages find each other through global symbols, and this one doesn't import the other: the sending, the
 * key, the redaction and the queue are the main package's. The SDK's own requests run outside tracing, so they don't
 * become spans nor an endless loop.
 *
 * OpenTelemetry belongs to the app (a peer dependency, within a version range): whoever uses it updates it in their
 * normal flow. An app that already sets up its own OpenTelemetry doesn't call `startTracing`: it adds
 * `fitaSpanProcessor()` to its processors, and there is a single OpenTelemetry.
 *
 * Without the `instrumentations` list, it turns on by itself the OpenTelemetry ones the app has installed
 * (Postgres, MySQL, Redis, Prisma, Mongo, BullMQ, Koa, Nest…), found the way the app would find them. Sampling is in
 * `sampling.ts`: the sampled fraction, and the whole trace of every request with an error.
 */

import { context, propagation, trace } from '@opentelemetry/api';
import { AsyncLocalStorageContextManager } from '@opentelemetry/context-async-hooks';
import { W3CTraceContextPropagator } from '@opentelemetry/core';
import { registerInstrumentations, type Instrumentation } from '@opentelemetry/instrumentation';
import { HttpInstrumentation } from '@opentelemetry/instrumentation-http';
import { UndiciInstrumentation } from '@opentelemetry/instrumentation-undici';
import { TracerProvider } from '@opentelemetry/sdk-trace';

import { frameworkRoute } from '../../shared/src/route.ts';
import { messageOf } from '../../shared/src/safe.ts';
import { registry, STARTED } from '../../shared/src/tracing-link.ts';
import {
	installedInstrumentations,
	KNOWN_INSTRUMENTATIONS,
	warnUnsupported
} from './instrumentations.ts';
import { fitaSpanProcessor } from './processor.ts';
import { FitaSampler } from './sampling.ts';
import { sampleRate, warn } from './sink.ts';

export { installedInstrumentations, KNOWN_INSTRUMENTATIONS } from './instrumentations.ts';
export { fitaSpanProcessor } from './processor.ts';

export type TracingOptions = {
	/**
	 * The fraction of requests that become traces (`0.1` = 10%); one with an error is sent whole even outside it.
	 * `FITA_SAMPLE_RATE` and the `sampleRate` of `fita.init` win over this one. With none of them, 1.
	 */
	sampleRate?: number | undefined;
	/**
	 * The OpenTelemetry instrumentations, besides http and fetch. Without the list, the ones the app has installed
	 * turn on by themselves (Postgres, MySQL, Redis, Prisma, Mongo, BullMQ, Express, Koa, Nest…). With the list, only
	 * those in it (and Express, if installed).
	 */
	instrumentations?: Instrumentation[] | undefined;
};

export interface Tracing {
	/** Sends the spans that are left and turns tracing off. */
	shutdown(): Promise<void>;
}

/**
 * Turns the instrumentations on: http and fetch always, and those in the app's list or, without it, the ones it has
 * installed. Returns how to turn them off. One that breaks when turning on is left out, with a warning, and the app
 * starts with the others.
 */
/**
 * The modules the instrumentations turned on hook (`http`, `express`, `pg`…): the ESM hook wraps only these
 * (`register`), as `@sentry/node` does with `onlyIncludeInstrumentedModules`. Wrapping every module freezes an export
 * the module reassigns after loading: SvelteKit's `hooks` stayed `false`, and every request answered 500.
 */
const hooked = new Set<string>();

/** The modules the instrumentations hook, for the ESM hook's `include`. */
export function instrumentedModules(): string[] {
	return [...hooked];
}

function remember(one: Instrumentation): void {
	try {
		const definitions = (
			one as { getModuleDefinitions?: () => { name?: unknown }[] }
		).getModuleDefinitions?.();
		for (const d of definitions ?? []) if (typeof d.name === 'string') hooked.add(d.name);
	} catch {
		// an instrumentation without the list keeps working through `require`
	}
}

function instrument(provider: TracerProvider, given: Instrumentation[] | undefined): () => void {
	const extra = Array.isArray(given)
		? [...installedInstrumentations(KNOWN_INSTRUMENTATIONS.slice(0, 1)), ...given]
		: installedInstrumentations();
	// one per name: the one in the app's list wins over the one found automatically
	const byName = new Map<string, Instrumentation>();
	// the request's span gets the route the framework left on the Node request (SvelteKit, Nuxt, Next…), which
	// OpenTelemetry alone only knows from Express: without it, Fita names the request by its method
	const http = new HttpInstrumentation({
		applyCustomAttributesOnSpan: (span, request) => {
			const route = frameworkRoute(request);
			if (route) span.setAttribute('http.route', route);
		}
	});
	for (const one of [http, new UndiciInstrumentation(), ...extra])
		if (one?.instrumentationName) byName.set(one.instrumentationName, one);
	const stops = [...byName].map(([name, one]) => {
		try {
			const stop = registerInstrumentations({ tracerProvider: provider, instrumentations: [one] });
			remember(one);
			warnUnsupported(one);
			return stop;
		} catch (e) {
			warn(
				`traces:${name}`,
				`the instrumentation ${name} did not turn on, and is left out: ${messageOf(e)}`
			);
			return () => {};
		}
	});
	return () => {
		for (const stop of stops) stop();
	};
}

/** Turns tracing on. Call it before the app loads http and Express (`register` does that). */
export function startTracing(options: TracingOptions = {}): Tracing {
	const started = registry[STARTED] as Tracing | undefined;
	if (started) return started;

	const processor = fitaSpanProcessor();
	const provider = new TracerProvider({
		sampler: new FitaSampler(() => sampleRate(options.sampleRate)),
		spanProcessors: [processor]
	});

	// The app already has an OpenTelemetry on: two would fight over the same place, and ours would see nothing.
	if (!trace.setGlobalTracerProvider(provider)) {
		void provider.shutdown().catch(() => {});
		warn(
			'traces:other',
			'the app already has an OpenTelemetry on: add fitaSpanProcessor() to its processors, instead of startTracing.'
		);
		return { shutdown: () => Promise.resolve() };
	}

	const manager = new AsyncLocalStorageContextManager().enable();
	context.setGlobalContextManager(manager);
	propagation.setGlobalPropagator(new W3CTraceContextPropagator());

	const unregister = instrument(provider, options.instrumentations);

	const tracing: Tracing = {
		async shutdown() {
			unregister();
			await provider.shutdown().catch(() => {});
			manager.disable();
			trace.disable();
			context.disable();
			propagation.disable();
			delete registry[STARTED];
		}
	};
	registry[STARTED] = tracing;
	return tracing;
}
