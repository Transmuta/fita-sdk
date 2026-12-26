/**
 * The edge client: logs, errors, Analytics and flags with `fetch` only, for Cloudflare Workers, Vercel Edge, Deno and
 * Bun. The same payloads as `@fita-sh/node` (the logs list, the Sentry envelope, the events list) through the same
 * redaction and the same queues, shaped like `@logtail/edge` and `@sentry/cloudflare`:
 *
 * - `withExecutionContext(ctx)` gives a client whose sends are handed to the request's `ctx.waitUntil`: the runtime
 *   keeps the worker alive until they reach Fita, after the response went out;
 * - `forUser(id)` gives a client whose logs, errors, events and flags are that user's, on any runtime;
 *   `withUser(id, fn)` does the same through `AsyncLocalStorage`, where the runtime has it (Vercel Edge; Workers with
 *   the `nodejs_als` flag), and only for the synchronous part of `fn` where it doesn't;
 * - `withFita` (worker.ts) wraps the worker's handlers and does all of this on its own.
 *
 * No call throws in the app: a defect becomes a console warning, once a minute per topic.
 */

import { createBurst, burstMessage, type Burst } from '../../shared/src/burst.ts';
import { withDebugIds } from '../../shared/src/debug-ids.ts';
import { plainError } from '../../shared/src/error-details.ts';
import { createSentErrors, envelope, eventId, exceptionValues } from '../../shared/src/errors.ts';
import { createGuard, type Guard } from '../../shared/src/guard.ts';
import { LEVELS, type Level } from '../../shared/src/options.ts';
import { prepare } from '../../shared/src/outgoing.ts';
import { attempt, isError, isObject, readFields, UNREADABLE } from '../../shared/src/safe.ts';
import { cut } from '../../shared/src/text.ts';
import {
	keptTraits,
	mergeTraits,
	personId,
	readTraits,
	type Device,
	type PropertyValue,
	type Traits
} from '../../shared/src/person.ts';
import {
	fetchTransport,
	Lane,
	type LaneOptions,
	type Transport
} from '../../shared/src/transport.ts';
import { readConfig, type Config, type EdgeOptions, type SendItem } from './config.ts';
import { createFlags, type FlagUser, type Flags } from './flags.ts';
import { VERSION } from './version.ts';

export type Fields = Record<string, unknown>;
export type { Device, PropertyValue, Traits };

/** What the runtime gives a request to keep working after the response (Workers' `ctx`, Vercel's `event`). */
export type ExecutionContext = { waitUntil(promise: Promise<unknown>): void };

/** The request an error happened in: only the method and the path go, without the query. */
export type ErrorRequest = { method?: string | undefined; path?: string | undefined };

export interface EdgeFita {
	/** Turns the SDK on. Calling it again does nothing (the first configuration stands). */
	init(options?: EdgeOptions): void;
	debug(message: string, fields?: Fields | Error): void;
	info(message: string, fields?: Fields | Error): void;
	warn(message: string, fields?: Fields | Error): void;
	error(message: string, fields?: Fields | Error): void;
	/** Sends an error. Returns the event id, or `undefined`. */
	captureError(error: unknown, fields?: Fields, request?: ErrorRequest): string | undefined;
	identify(id: string | number, traits?: Traits): void;
	track(event: string, properties?: Fields): void;
	flag(name: string, fallback: boolean): boolean;
	variant(name: string, fallback: string): string;
	/** A client whose logs, errors, events and flags are user `id`'s, on any runtime. */
	forUser(id: string | number, traits?: Traits): EdgeFita;
	/** Runs `fn` as user `id` (through `AsyncLocalStorage` where the runtime has it). */
	withUser<T>(id: string | number, fn: () => T): T;
	/** The same, saying who the user is for the flags: `{ email, company, properties, device }`. */
	withUser<T>(id: string | number, traits: Traits, fn: () => T): T;
	/** A client whose sends the request's `waitUntil` keeps alive until they reach Fita. */
	withExecutionContext(ctx: ExecutionContext): EdgeFita;
	/** Waits for the flag rules for up to `timeoutMs` (1 s). Never fails: `true` if they arrived. */
	ready(timeoutMs?: number): Promise<boolean>;
	/** Sends what is in the queues and waits up to `timeoutMs` (2 s). `true` if everything was sent. */
	flush(timeoutMs?: number): Promise<boolean>;
	/** `flush`, then turns off. */
	close(timeoutMs?: number): Promise<boolean>;
}

export const USER_AGENT: string = `fita-sh-edge/${VERSION}`;
/** Where each client keeps the capture of the error that escaped a handler (`withFita`), as unhandled. */
export const UNHANDLED: unique symbol = Symbol.for('fita.sh/edge/unhandled') as never;
const SDK = { name: 'fita-sh.edge', version: VERSION };
const TIMEOUT_MS = 10_000;

/** Who the calls are about, and the variant each flag gave them: their logs and errors carry it (`flag.<name>`). */
type Scope = { user: FlagUser; flags: Record<string, string> };
type View = { scope?: Scope | undefined; ctx?: ExecutionContext | undefined };
type Store<T> = { getStore(): T | undefined; run<R>(store: T, fn: () => R): R };
type Running = {
	config: Config;
	lanes: Record<'log' | 'error' | 'event', Lane>;
	flags: Flags;
	burst: Burst;
};

/** Which runtime this is, for the error's context. */
function runtimeName(): string {
	const g = globalThis as Record<string, unknown>;
	if (typeof g['EdgeRuntime'] === 'string') return 'vercel-edge';
	if (
		attempt(() => (g['navigator'] as { userAgent?: string } | undefined)?.userAgent, '') ===
		'Cloudflare-Workers'
	)
		return 'cloudflare';
	if (g['Deno']) return 'deno';
	if (g['Bun']) return 'bun';
	return 'edge';
}

/** gzip through the runtime's CompressionStream, where there is one. */
async function gzip(body: string): Promise<Uint8Array> {
	const stream = new Blob([body]).stream().pipeThrough(new CompressionStream('gzip'));
	return new Uint8Array(await new Response(stream).arrayBuffer());
}

/** A new client. The package exports one (`fita`); the tests and `withFita` with another client create their own. */
export function createFita(
	deps: { fetch?: typeof fetch; console?: Console; asyncLocalStorage?: Store<Scope> } = {}
): EdgeFita {
	const out = deps.console ?? console;
	const guard: Guard = createGuard(out);
	const doFetch =
		deps.fetch ?? ((input: RequestInfo | URL, init?: RequestInit) => fetch(input, init));
	const AsyncStorage = (globalThis as { AsyncLocalStorage?: new () => Store<Scope> })
		.AsyncLocalStorage;
	const storage: Store<Scope> | undefined =
		deps.asyncLocalStorage ??
		(AsyncStorage ? attempt(() => new AsyncStorage(), undefined) : undefined);
	let syncScope: Scope | undefined;
	let sdk: Running | undefined;
	let closed = false;
	const captured = createSentErrors();
	// the background work of the client without a request (`ready`, the rules): `flush` waits for it
	const pendingWork = new Set<Promise<unknown>>();

	const live = () => (closed ? undefined : sdk);
	const refused = (what: string) => (status: number, code: string) =>
		guard.warn(
			`refused:${what}:${status}`,
			`${what}: ${status === 401 ? 'the key was rejected; check the key' : `rejected (${status} ${code})`}. What was rejected is not sent again.`
		);

	function lanesOf(c: Config, send: Transport): Running['lanes'] {
		const bearer = {
			authorization: `Bearer ${c.key.value}`,
			'content-type': 'application/json',
			'user-agent': USER_AGENT
		};
		const list = (path: string) => (items: string[]) =>
			send({ url: `${c.host}${path}`, headers: bearer, body: `[${items.join(',')}]` });
		const lane = (what: string, o: Pick<LaneOptions, 'send'> & Partial<LaneOptions>) =>
			new Lane({
				...c.batch,
				maxBuffer: 2 * 1024 * 1024,
				onRefused: refused(what),
				onDropped: (n) =>
					guard.warn(
						`dropped:${what}`,
						`the ${what} queue is full: ${n} items dropped, lowest level first.`
					),
				...o
			});
		return {
			log: lane('logs', { send: list('/v1/logs') }),
			event: lane('events', { send: list('/v1/events') }),
			error: lane('errors', {
				maxItems: 1,
				intervalMs: 0,
				// a worker opens at most six connections at once
				parallel: 6,
				send: ([item]) =>
					send({
						url: `${c.host}/api/1/envelope/`,
						headers: {
							'content-type': 'application/x-sentry-envelope',
							'x-sentry-auth': `Sentry sentry_version=7, sentry_key=${c.key.value}, sentry_client=${USER_AGENT}`,
							'user-agent': USER_AGENT
						},
						body: item ?? ''
					})
			})
		};
	}

	/** Puts an item through `beforeSend` and redaction, in its queue; with a request, keeps it alive until it goes. */
	function put(
		on: Running,
		view: View,
		item: SendItem,
		priority: number,
		toText: (data: Record<string, unknown>) => string = JSON.stringify
	): void {
		const data = prepare(item, on.config, guard);
		if (!data) return;
		if (on.config.dryRun) {
			guard.print(
				`(development, not sent) ${item.type}`,
				attempt(() => JSON.stringify(data), UNREADABLE)
			);
			return;
		}
		on.lanes[item.type].push(toText(data), priority);
		keepAlive(view);
	}

	// One `waitUntil` per turn of the request, and not one per call.
	const scheduled = new WeakSet<ExecutionContext>();
	function keepAlive(view: View): void {
		const ctx = view.ctx;
		if (!ctx || scheduled.has(ctx)) return;
		scheduled.add(ctx);
		queueMicrotask(() => {
			scheduled.delete(ctx);
			attempt(() => ctx.waitUntil(flush(TIMEOUT_MS)), undefined);
		});
	}

	function background(view: View, work: Promise<unknown>): void {
		if (view.ctx) {
			const ctx = view.ctx;
			attempt(() => ctx.waitUntil(work.catch(() => {})), undefined);
			return;
		}
		pendingWork.add(work);
		void work.finally(() => pendingWork.delete(work));
	}

	const scopeOf = (view: View): Scope | undefined => view.scope ?? storage?.getStore() ?? syncScope;

	function base(c: Config, view: View): Record<string, unknown> {
		const data: Record<string, unknown> = { service: c.service, env: c.env };
		if (c.release) data['release'] = c.release;
		const user = scopeOf(view)?.user;
		if (user) data['user_id'] = user.id;
		for (const [name, variant] of Object.entries(scopeOf(view)?.flags ?? {}))
			data[`flag.${name}`] = variant;
		return data;
	}

	function sayDropped(on: Running, view: View, n: number): void {
		guard.warn('burst', `${burstMessage(n)} (burst option). The ones over it don't reach Fita.`);
		put(
			on,
			view,
			{
				type: 'log',
				data: {
					...base(on.config, view),
					dt: new Date().toISOString(),
					level: 'warn',
					message: burstMessage(n),
					'fita.dropped': n
				}
			},
			LEVELS.warn
		);
	}

	function log(view: View, level: Level, message: unknown, fields?: Fields | Error): void {
		const on = live();
		if (!on || LEVELS[level] < on.config.minLevel) return;
		const { keep, summary } = on.burst.admit(Date.now(), LEVELS[level] >= LEVELS.warn);
		if (summary) sayDropped(on, view, summary);
		if (!keep) return;
		const data: Record<string, unknown> = {
			...(isError(fields)
				? // `error('failed', err)`: an error has no fields to spread, and would be lost
					{ error: plainError(fields) }
				: fields && typeof fields === 'object'
					? readFields(fields)
					: {}),
			...base(on.config, view),
			dt: new Date().toISOString(),
			level,
			message: typeof message === 'string' ? message : attempt(() => String(message), UNREADABLE)
		};
		put(on, view, { type: 'log', data }, LEVELS[level]);
	}

	function capture(
		view: View,
		error: unknown,
		handled: boolean,
		mechanism: string,
		fields?: Fields,
		request?: ErrorRequest
	): string | undefined {
		const on = live();
		if (!on) return undefined;
		const before = captured.idOf(error);
		if (before) return before;
		const id = eventId();
		captured.remember(error, id);
		const c = on.config;
		const values = exceptionValues(error, c.policy);
		const last = values.at(-1);
		if (last) Object.assign(last, { mechanism: { type: mechanism, handled } });
		const user = scopeOf(view)?.user;
		const sent: Record<string, string> = {};
		if (request?.method) sent['method'] = request.method.slice(0, 16);
		if (request?.path) sent['url'] = cut(request.path.split(/[?#]/)[0]!, 2000);
		const data = {
			event_id: id,
			timestamp: Date.now() / 1000,
			platform: 'javascript',
			level: 'error',
			environment: c.env,
			exception: { values },
			tags: {
				service: c.service,
				...Object.fromEntries(
					Object.entries(scopeOf(view)?.flags ?? {}).map(([name, variant]) => [
						`flag.${name}`,
						variant
					])
				)
			},
			extra: fields && typeof fields === 'object' ? readFields(fields) : {},
			contexts: { runtime: { name: runtimeName() } },
			sdk: SDK,
			...(c.release ? { release: c.release } : {}),
			...(Object.keys(sent).length ? { request: sent } : {}),
			...(user ? { user: { id: user.id, ...(user.email ? { email: user.email } : {}) } } : {})
		};
		put(on, view, { type: 'error', data }, 3, (clean) =>
			envelope(withDebugIds({ ...clean, event_id: id }, c.policy), SDK)
		);
		return id;
	}

	const person = (id: string) => ({
		person_id: cut(id, 128),
		visitor_id: cut(id, 64),
		session_id: 'server'
	});

	function sendEvent(view: View, data: Record<string, unknown>, priority = 2): void {
		const on = live();
		if (on)
			put(
				on,
				view,
				{ type: 'event', data: { ...data, env: on.config.env, dt: new Date().toISOString() } },
				priority
			);
	}

	function start(c: Config): void {
		const send = fetchTransport({
			timeoutMs: TIMEOUT_MS,
			fetch: doFetch,
			...(typeof CompressionStream === 'function' ? { gzip } : {})
		});
		const ask = (url: string, init: RequestInit) =>
			doFetch(url, {
				...init,
				headers: { ...(init.headers as Record<string, string>), 'user-agent': USER_AGENT },
				signal: AbortSignal.timeout(TIMEOUT_MS),
				// a redirect isn't followed (the key doesn't go to another address); Workers refuse 'error'
				redirect: 'manual'
			});
		sdk = {
			config: c,
			lanes: lanesOf(c, send),
			burst: createBurst(c.burst),
			flags: createFlags(
				c,
				ask,
				(work) => background(currentView ?? {}, work),
				(status) => refused('flags')(status, 'flags'),
				(topic, message) => guard.warn(topic, message),
				(flag, variant, id) =>
					sendEvent(currentView ?? {}, { type: 'exposure', flag, variant, ...person(id) }, 1)
			)
		};
	}

	// the view of the call deciding a flag, for the rules' fetch and the exposure to go through its request
	let currentView: View | undefined;

	async function flush(timeoutMs: number): Promise<boolean> {
		const on = sdk;
		if (!on) return true;
		const dropped = closed ? 0 : on.burst.drain();
		if (dropped) sayDropped(on, {}, dropped);
		// the timer is cleared after the race: left running, it would keep a Node, Bun or Deno process up
		let timer: ReturnType<typeof setTimeout> | undefined;
		await Promise.race([
			Promise.all([...pendingWork]).catch(() => {}),
			new Promise((resolve) => (timer = setTimeout(resolve, Math.min(timeoutMs, TIMEOUT_MS))))
		]);
		clearTimeout(timer);
		const results = await Promise.all(
			Object.values(on.lanes).map((lane) => lane.flush(timeoutMs, true))
		);
		return results.every(Boolean);
	}

	function decide(view: View, name: string) {
		const on = live();
		if (!on) return undefined;
		currentView = view;
		try {
			const scope = scopeOf(view);
			const decision = on.flags.decide(name, scope?.user);
			if (decision && scope) scope.flags[name] = decision.variant;
			return decision;
		} finally {
			currentView = undefined;
		}
	}

	function api(view: View): EdgeFita {
		const self: EdgeFita = {
			init(o: EdgeOptions = {}): void {
				guard.run('init', undefined, () => {
					if (sdk || closed) {
						guard.warn('init:twice', 'fita.init was called again; the first configuration stands.');
						return;
					}
					if (o.enabled === false) return;
					const config = readConfig(o, guard.warn);
					if (config) start(config);
				});
			},
			debug: (m, f) => guard.run('debug', undefined, () => log(view, 'debug', m, f)),
			info: (m, f) => guard.run('info', undefined, () => log(view, 'info', m, f)),
			warn: (m, f) => guard.run('warn', undefined, () => log(view, 'warn', m, f)),
			error: (m, f) => guard.run('error', undefined, () => log(view, 'error', m, f)),
			captureError: (error, fields, request) =>
				guard.run('captureError', undefined, () =>
					capture(view, error, true, 'generic', fields, request)
				),
			identify(id, traits = {}): void {
				guard.run('identify', undefined, () => {
					const pid = personId(id);
					if (!pid) return;
					const known = readTraits(traits);
					const user = scopeOf(view)?.user;
					if (user?.id === pid) mergeTraits(user, known);
					sendEvent(view, {
						type: 'identify',
						traits: keptTraits(known, live()?.config.keepProperties ?? []),
						...person(pid)
					});
				});
			},
			track(event, properties = {}): void {
				guard.run('track', undefined, () => {
					if (typeof event !== 'string' || !event) return;
					const id = scopeOf(view)?.user.id;
					const plain = isObject(properties) && attempt(() => !Array.isArray(properties), true);
					sendEvent(view, {
						type: 'event',
						name: cut(event, 200),
						properties: plain ? readFields(properties) : properties,
						...(id ? person(id) : { visitor_id: 'server', session_id: 'server' })
					});
				});
			},
			flag: (name, fallback) =>
				guard.run('flag', fallback, () => {
					const d = decide(view, name);
					return d ? d.variant === 'on' : fallback;
				}),
			variant: (name, fallback) =>
				guard.run('variant', fallback, () => {
					const d = decide(view, name);
					if (!d) return fallback;
					return d.kind === 'config' ? d.value : d.variant;
				}),
			forUser(id, traits = {}) {
				const user = personId(id);
				if (!user) return self;
				const known = readTraits(traits);
				return api({ ...view, scope: { user: { ...known, id: user }, flags: {} } });
			},
			withUser<T>(id: string | number, second: Traits | (() => T), third?: () => T): T {
				const fn = typeof second === 'function' ? second : third;
				if (typeof fn !== 'function') return undefined as T;
				const user = personId(id);
				if (!user) return fn();
				const traits = typeof second === 'function' ? {} : attempt(() => readTraits(second), {});
				const scope: Scope = { user: { ...traits, id: user }, flags: {} };
				if (storage) return storage.run(scope, fn);
				const before = syncScope;
				syncScope = scope;
				try {
					return fn();
				} finally {
					syncScope = before;
				}
			},
			withExecutionContext: (ctx) =>
				ctx && typeof ctx.waitUntil === 'function' ? api({ ...view, ctx }) : self,
			ready: (timeoutMs = 1000) =>
				guard.run('ready', Promise.resolve(false), () => {
					const on = live();
					if (!on) return Promise.resolve(false);
					currentView = view;
					try {
						return on.flags.ready(timeoutMs).catch(() => false);
					} finally {
						currentView = undefined;
					}
				}),
			flush: (timeoutMs = 2000) => flush(timeoutMs).catch(() => false),
			async close(timeoutMs = 2000): Promise<boolean> {
				if (closed) return true;
				const done = await flush(timeoutMs).catch(() => false);
				closed = true;
				for (const lane of Object.values(sdk?.lanes ?? {})) lane.close();
				return done;
			}
		};
		// the error that escaped the worker's handler (`withFita`): unhandled, with the request
		Object.defineProperty(self, UNHANDLED, {
			value: (error: unknown, mechanism: string, request?: ErrorRequest) =>
				guard.run(mechanism, undefined, () =>
					capture(view, error, false, mechanism, undefined, request)
				)
		});
		return self;
	}

	return api({});
}

/** The internal way for `withFita` to capture the error that escaped, as unhandled. */
export function captureUnhandled(
	client: EdgeFita,
	error: unknown,
	mechanism: string,
	request?: ErrorRequest
): void {
	const internal = (
		client as unknown as Record<
			symbol,
			((e: unknown, m: string, r?: ErrorRequest) => void) | undefined
		>
	)[UNHANDLED];
	if (internal) internal(error, mechanism, request);
	else client.captureError(error, undefined, request);
}
