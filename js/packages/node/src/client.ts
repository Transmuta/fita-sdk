/**
 * Fita's SDK for Node (https://fita.sh/docs/sdk). A single object, `fita`, with contract 1: logs, errors,
 * metrics, Analytics, Flags and the request's user.
 *
 * The rules that apply to everything here:
 *   - **it never takes the app down.** Every public call swallows its own error (`guard.ts`), and an internal
 *     error becomes a console warning, at most once a minute. With Fita unreachable, the app carries on as usual,
 *     and flags answer the `fallback` or the last rules stored;
 *   - **nothing goes out without redaction** (`outbox.ts`), which runs after `beforeSend`: not even the app's own
 *     code can send a password by accident;
 *   - **the key only goes over HTTPS** and in the header, never in the address.
 *
 * This file only puts the parts together, and they are created in `init`. They are functions that return only what
 * is used of them: the state, and the key with it, stays enclosed, and an app's `console.log(fita)` doesn't show it.
 */

import { LEVELS } from '../../shared/src/options.ts';
import { redact } from '../../shared/src/redact.ts';
import { keptTraits, mergeTraits, personId, readTraits } from '../../shared/src/person.ts';
import { plainError } from '../../shared/src/error-details.ts';
import { attempt, isError, readFields, whenEnds } from '../../shared/src/safe.ts';
import { cut } from '../../shared/src/text.ts';
import { logStep } from '../../shared/src/trail.ts';
import { burstMessage, createBurst, type Burst } from '../../shared/src/burst.ts';
import { registry, SINK, TRACING, type SpanSink } from '../../shared/src/tracing-link.ts';
import { waitMs } from '../../shared/src/transport.ts';
import { traced } from './bridge.ts';
import { readConfig, type Config } from './config.ts';
import { watchConsole } from './console.ts';
import { env } from './discover.ts';
import { createErrors, type Errors, type Mechanism } from './errors.ts';
import { watchExit, watchUncaught } from './exit.ts';
import { createGuard, type Guard } from './guard.ts';
import { unreachable } from './http.ts';
import { INTERNAL, type ErrorRequest, type Internal } from './internal.ts';
import { messageText } from './message.ts';
import { createMeter, type Meter } from './meter.ts';
import { createNetwork, type Network } from './network.ts';
import { createOutbox, type Outbox } from './outbox.ts';
import { createFlags, type Flags } from './rules.ts';
import { routeOfRequest } from './requests.ts';
import { createScopes } from './scope.ts';
import { watchSteps } from './steps.ts';
import { createHeartbeats, type Heartbeats } from './heartbeats.ts';
import type { Fields, Fita, Level, Options, Traits } from './types.ts';

/** The parts of a client that is on. */
type Running = {
	/** The burst cap on logs (contract/burst.json). */
	burst: Burst;
	config: Config;
	network: Network;
	outbox: Outbox;
	errors: Errors;
	flags: Flags;
	meter: Meter | undefined;
	heartbeats: Heartbeats;
};

/** The level of a step in Sentry's words (contract/breadcrumbs.json, `levels`). */
const CRUMB_LEVEL = { debug: 'debug', info: 'info', warn: 'warning', error: 'error' } as const;

type FlushOptions = {
	/**
	 * The wait keeps the process open: for the app's `flush` and `close`, and at the end of the script, which would
	 * otherwise end halfway through.
	 */
	hold?: boolean;
	/** The process is ending, and a queue that failed doesn't try again. */
	once?: boolean;
	/** This is the last send: the process's own numbers go too. */
	last?: boolean;
};

// The user in server-side Analytics: the device is the user themselves, and the session, the server.
const person = (id: string) => ({
	person_id: cut(id, 128),
	visitor_id: cut(id, 64),
	session_id: 'server'
});

/** Where `@fita-sh/node-tracing` delivers: it converts the spans, and the key, redaction and the queue are ours. */
function publishSink(c: Config, outbox: Outbox, guard: Guard): () => void {
	const sink: SpanSink = {
		sendSpans(resourceSpans) {
			if (c.dryRun) guard.print('(development, not sent) trace');
			else outbox.putReady('spans', JSON.stringify(resourceSpans));
		},
		clean: (attributes) => redact(attributes, c.policy) as Record<string, unknown>,
		resource: () => ({ service: c.service, env: c.env, release: c.release }),
		sampleRate: () => c.sampleRate,
		ignoredPaths: () => c.ignorePaths,
		ignoresStaticAssets: () => c.ignoreStaticAssets,
		fullPaths: () => c.breadcrumbPaths === 'full',
		propagationTargets: () => c.propagationTargets,
		warn: guard.warn
	};
	registry[SINK] = sink;
	return () => {
		if (registry[SINK] === sink) delete registry[SINK];
	};
}

/** A new client. The package exports a single one (`fita`); the tests create their own. */
export function createClient(
	deps: {
		fetch?: typeof fetch;
		console?: Console;
		metricsIntervalMs?: number;
		flagsIntervalMs?: number;
	} = {}
): Fita {
	const out = deps.console ?? console;
	const guard = createGuard(out);
	const scopes = createScopes();
	const cleanups: (() => void)[] = [];
	// the parts stay after `close`: flags keep answering with the last rules
	let sdk: Running | undefined;
	let closed = false;
	// `init` ran, even if it left the SDK off: from there on, silence is what the app chose or was warned about
	let asked = false;

	/** Warns once that a call came before `init`, and what it gave Fita is lost. */
	function early(what: string): void {
		if (asked || closed) return;
		asked = true;
		if (env('FITA_ENABLED') === 'false') return;
		guard.warn(
			'early',
			`${what} was used before fita.init: until it runs, nothing is sent and flags answer the fallback. Call fita.init first, when the app starts.`
		);
	}

	/** The parts, while the SDK is on. */
	const live = () => (closed ? undefined : sdk);

	/** What goes in every log: whose it is, and the span it happened in. */
	function base(c: Config): Record<string, unknown> {
		const scope = scopes.current();
		const data: Record<string, unknown> = { service: c.service, env: c.env };
		if (c.release) data['release'] = c.release;
		if (scope) {
			data['user_id'] = scope.user.id;
			for (const [name, variant] of Object.entries(scope.flags)) data[`flag.${name}`] = variant;
		}
		const span = traced((t) => t.current());
		if (span) {
			data['trace_id'] = span.traceId;
			data['span_id'] = span.spanId;
		}
		return data;
	}

	/** The SDK's own warn log with what the burst cap dropped, which doesn't count against it. */
	function sayDropped(on: Running, n: number): void {
		guard.warn('burst', `${burstMessage(n)} (burst option). The ones over it don't reach Fita.`);
		on.outbox.put(
			{
				type: 'log',
				data: {
					...base(on.config),
					dt: new Date().toISOString(),
					level: 'warn',
					message: burstMessage(n),
					'fita.dropped': n
				}
			},
			LEVELS.warn
		);
	}

	function log(level: Level, message: unknown, fields?: Fields | Error, origin?: string): void {
		early(origin ?? `fita.${level}`);
		const on = live();
		if (!on || LEVELS[level] < on.config.minLevel) return;
		const text = typeof message === 'string' ? message : messageText([message], on.config.policy);
		const context = scopes.context();
		// the step is the log's level and message, without its fields (contract/breadcrumbs.json)
		if (on.config.breadcrumbs)
			context?.trail.add({ category: 'log', level: CRUMB_LEVEL[level], message: logStep(text) });
		const { keep, summary } = on.burst.admit(Date.now(), LEVELS[level] >= LEVELS.warn);
		if (summary) sayDropped(on, summary);
		if (!keep) return;
		const data: Record<string, unknown> = {
			...context?.fields,
			...(isError(fields)
				? // `fita.error('failed', err)`: an error has no fields to spread, and would be lost
					{ error: plainError(fields) }
				: fields && typeof fields === 'object'
					? readFields(fields)
					: {}),
			...base(on.config),
			dt: new Date().toISOString(),
			level,
			message: text
		};
		if (origin) data['logger'] = origin;
		on.outbox.put({ type: 'log', data }, LEVELS[level]);
	}

	function capture(
		error: unknown,
		mechanism: Mechanism,
		fields?: Fields,
		request?: ErrorRequest
	): string | undefined {
		early('fita.captureError');
		return live()?.errors.capture(error, mechanism, fields, request);
	}

	function sendEvent(data: Record<string, unknown>, priority = 2): void {
		early(data['type'] === 'identify' ? 'fita.identify' : 'fita.track');
		const on = live();
		on?.outbox.put(
			{ type: 'event', data: { ...data, env: on.config.env, dt: new Date().toISOString() } },
			priority
		);
	}

	// There is a single deadline, for the spans and the queues.
	async function flush(
		timeoutMs: number,
		{ hold = false, once = false, last = true }: FlushOptions = {}
	): Promise<boolean> {
		const until = Date.now() + timeoutMs;
		const dropped = sdk && !closed ? sdk.burst.drain() : 0;
		if (sdk && dropped) sayDropped(sdk, dropped);
		if (last) sdk?.meter?.sendLast();
		else sdk?.meter?.send();
		// the spans still in OpenTelemetry's batch enter the queue first, with a time limit
		const spans = traced((t) => t.flush?.());
		if (spans) {
			// what is already queued doesn't wait for them: an app that ends on its own signal may exit first
			void sdk?.outbox.flush(timeoutMs, false, once);
			await Promise.race([
				spans.catch(() => {}),
				new Promise<void>((resolve) => {
					const t = setTimeout(resolve, waitMs(Math.max(50, timeoutMs / 2)));
					if (!hold) t.unref();
				})
			]);
		}
		return sdk?.outbox.flush(Math.max(0, until - Date.now()), hold, once) ?? true;
	}

	/** Turns the parts on. The order matters: what listens to the app comes in once there is somewhere to send. */
	function start(c: Config): void {
		const network = createNetwork(deps.fetch);
		const outbox = createOutbox(c, network.send, guard);
		const errors = createErrors(c, scopes, outbox);
		const flags = createFlags(c, network, guard, (flag, variant, id) =>
			sendEvent({ type: 'exposure', flag, variant, ...person(id) }, 1)
		);
		const running: Running = {
			config: c,
			network,
			outbox,
			errors,
			flags,
			meter: undefined,
			burst: createBurst(c.burst),
			heartbeats: createHeartbeats(c, outbox, guard)
		};
		sdk = running;
		cleanups.push(() => flags.stop(), publishSink(c, outbox, guard));
		// with breadcrumbs off, each request still has a context of its own: the device its flags are decided for
		cleanups.push(
			watchSteps(scopes, c.host, {
				outgoing: c.breadcrumbs,
				fullPaths: c.breadcrumbPaths === 'full'
			})
		);
		if (c.console)
			cleanups.push(
				watchConsole(out, c.policy, guard, (level, message, fields) =>
					log(level, message, fields, 'console')
				)
			);
		if (c.captureUncaught)
			cleanups.push(
				watchUncaught({
					capture: (error, type) =>
						guard.run('uncaught', undefined, () => capture(error, { type, handled: false })),
					alias: (error, id) => errors.alias(error, id),
					flush: (timeoutMs) => flush(timeoutMs, { once: true })
				})
			);
		if (c.flushOnExit)
			cleanups.push(
				watchExit({
					pending: () => outbox.pending() + (running.meter?.pending() ?? 0),
					unreachable,
					giveUp: () => network.giveUp(),
					flush
				})
			);
		const meter = createMeter(c, outbox, guard, deps.metricsIntervalMs);
		running.meter = meter;
		cleanups.push(() => meter?.stop());
		if (!c.dryRun) flags.start();
	}

	const api: Fita = {
		init(o: Options = {}): void {
			guard.run('init', undefined, () => {
				asked = true;
				if (sdk || closed) {
					guard.warn('init:twice', 'fita.init was called again; the first configuration stands.');
					return;
				}
				if (o.enabled === false || env('FITA_ENABLED') === 'false') return;
				const config = readConfig(o, guard.warn);
				if (!config) return;
				if (config.release === undefined && !config.dryRun)
					guard.warn(
						'init:release',
						"no release: set FITA_RELEASE to this deploy's commit (or `release` in fita.init), so Fita can tell which deploy an error started in. In Kubernetes, which reports no commit, put it in the image at build time or in the pod's env from a label: https://fita.sh/docs/sdk#release"
					);
				start(
					deps.flagsIntervalMs === undefined
						? config
						: { ...config, flagsIntervalMs: deps.flagsIntervalMs }
				);
			});
		},

		debug: (message, fields) => guard.run('debug', undefined, () => log('debug', message, fields)),
		info: (message, fields) => guard.run('info', undefined, () => log('info', message, fields)),
		warn: (message, fields) => guard.run('warn', undefined, () => log('warn', message, fields)),
		error: (message, fields) => guard.run('error', undefined, () => log('error', message, fields)),

		captureError: (error, fields) =>
			guard.run('captureError', undefined, () =>
				capture(error, { type: 'generic', handled: true }, fields)
			),

		identify(id, traits = {}): void {
			guard.run('identify', undefined, () => {
				const pid = personId(id);
				if (!pid) {
					guard.warn('identify', "identify needs the user's id: nothing was sent.");
					return;
				}
				const known = readTraits(traits);
				const user = scopes.current()?.user;
				if (user?.id === pid) mergeTraits(user, known);
				sendEvent({
					type: 'identify',
					traits: keptTraits(known, live()?.config.keepProperties ?? []),
					...person(pid)
				});
			});
		},

		track(event, properties = {}): void {
			guard.run('track', undefined, () => {
				if (typeof event !== 'string' || !event) return;
				const id = scopes.current()?.user.id;
				// the page is the route's template (`/orders/[id]`), never the address, and none outside a request
				const route = routeOfRequest(scopes.context()?.request);
				const isPlain =
					typeof properties === 'object' &&
					properties !== null &&
					attempt(() => !Array.isArray(properties), true);
				sendEvent({
					type: 'event',
					name: cut(event, 200),
					properties: isPlain ? readFields(properties) : properties,
					...(route ? { path: route } : {}),
					...(id ? person(id) : { visitor_id: 'server', session_id: 'server' })
				});
			});
		},

		metric: (name, value, labels, o) =>
			guard.run('metric', undefined, () => {
				early('fita.metric');
				sdk?.meter?.record(name, value, labels, o);
			}),

		flag: (name, fallback) =>
			guard.run('flag', fallback, () => {
				early('fita.flag');
				const d = sdk?.flags.decide(name, scopes.current(), scopes.context()?.device);
				return d ? d.variant === 'on' : fallback;
			}),

		variant: (name, fallback) =>
			guard.run('variant', fallback, () => {
				early('fita.variant');
				const d = sdk?.flags.decide(name, scopes.current(), scopes.context()?.device);
				if (!d) return fallback;
				return d.kind === 'config' ? d.value : d.variant;
			}),

		withUser<T>(id: string | number, second: Traits | (() => T), third?: () => T): T {
			const fn = typeof second === 'function' ? second : third;
			if (typeof fn !== 'function') return undefined as T;
			const user = personId(id);
			// nobody signed in: `fn` runs with no user
			if (!user) return fn();
			const traits = typeof second === 'function' ? {} : attempt(() => readTraits(second), {});
			return scopes.run(user, traits, fn);
		},

		withFields<T>(fields: Fields, fn: () => T): T {
			if (typeof fn !== 'function') return undefined as T;
			return scopes.withFields(fields, fn);
		},

		span<T>(name: string, fn: () => T, attributes?: Record<string, string | number | boolean>): T {
			if (typeof fn !== 'function') return undefined as T;
			// a tracing package that breaks before running `fn` doesn't keep it from running, once
			let ran = false;
			const once = () => {
				ran = true;
				return fn();
			};
			const bridge = registry[TRACING];
			if (!bridge?.span || typeof name !== 'string' || !name) return fn();
			try {
				return bridge.span(cut(name, 200), once, attributes);
			} catch (error) {
				if (ran) throw error;
				return fn();
			}
		},

		heartbeat: (slug, status = 'ok', o) =>
			guard.run('heartbeat', undefined, () => {
				early('fita.heartbeat');
				live()?.heartbeats.send(slug, status === 'error' ? 'error' : 'ok', o?.durationMs);
			}),

		withHeartbeat<T>(slug: string, fn: () => T): T {
			if (typeof fn !== 'function') return undefined as T;
			const started = performance.now();
			const say = (status: 'ok' | 'error') =>
				guard.run('heartbeat', undefined, () => {
					early('fita.withHeartbeat');
					live()?.heartbeats.send(slug, status, performance.now() - started);
				});
			let result: T;
			try {
				result = fn();
			} catch (error) {
				say('error');
				throw error;
			}
			return whenEnds(
				result,
				() => say('ok'),
				() => say('error')
			);
		},

		getAllFlags: () =>
			guard.run(
				'getAllFlags',
				{},
				() => sdk?.flags.decideAll(scopes.current(), false, scopes.context()?.device) ?? {}
			),

		getBrowserFlags: () =>
			guard.run(
				'getBrowserFlags',
				{},
				() => sdk?.flags.decideAll(scopes.current(), true, scopes.context()?.device) ?? {}
			),

		ready: (timeoutMs = 1000) => sdk?.flags.ready(timeoutMs) ?? Promise.resolve(false),

		flush: (timeoutMs = 2000) => flush(timeoutMs, { hold: true, last: false }).catch(() => false),

		async close(timeoutMs = 2000): Promise<boolean> {
			if (closed) return true;
			const done = await flush(timeoutMs, { hold: true }).catch(() => false);
			closed = true;
			sdk?.network.giveUp();
			sdk?.outbox.close();
			for (const cleanup of cleanups.splice(0)) cleanup();
			return done;
		}
	};

	const internal: Internal = {
		log: (level, message, fields, origin) =>
			guard.run(origin, undefined, () => log(level, message, fields, origin)),
		capture: (error, type, request, fields) =>
			guard.run(type, undefined, () => capture(error, { type, handled: false }, fields, request)),
		request: (fn) => scopes.request(fn),
		userLater: (read, fn) => scopes.runLater(() => attempt(read, undefined), fn),
		flush: (timeoutMs) => flush(timeoutMs, { hold: true, last: false }).catch(() => false)
	};
	Object.defineProperty(api, INTERNAL, { value: internal });
	return api;
}
