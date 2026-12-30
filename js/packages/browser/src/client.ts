/**
 * The Fita SDK in the browser (https://fita.sh/docs/sdk). A single object, `fita`, with the project's
 * **public** key: it sends the site's Analytics events, errors and logs, and reads the flags of whoever is
 * on the page. It reads no data from Fita.
 *
 * The rules here:
 *   - **it never takes the site down.** Every public call swallows its own error, and the internal warning
 *     goes to the console once a minute per subject;
 *   - **the secret key is rejected**, with a loud warning: it gives access to the project's data and cannot
 *     be in the code of a page;
 *   - **consent:** with `consent: 'pending'`, no Analytics and nothing stored on the device until
 *     `fita.consent(true)`. Errors and logs are always sent, without identifying the user;
 *   - **the `traceparent` goes only to the site itself** (and to `tracePropagationTargets`): sent to another
 *     site, it would break the CORS there and give away the trace id;
 *   - **browser traces** (the page load, the click, the request) are only sent when someone turns them on in
 *     Fita, at the fraction chosen there, and only with consent, like Analytics;
 *   - **what the user types is never sent**, and everything goes through redaction after `beforeSend`.
 *
 * This file only puts the parts together; they are created in `init`. The state stays locked inside them, and
 * a `console.log(fita)` from the site does not show the key.
 */

import { burstMessage, createBurst, type Burst } from '../../shared/src/burst.ts';
import { consoleText, watchConsole } from '../../shared/src/console.ts';
import { createGuard } from '../../shared/src/guard.ts';
import { plainError } from '../../shared/src/error-details.ts';
import { undoAll } from '../../shared/src/listen.ts';
import { LEVELS } from '../../shared/src/options.ts';
import { decisive, keptTraits, personId, readTraits } from '../../shared/src/person.ts';
import { attempt, isError, readFields } from '../../shared/src/safe.ts';
import { cut } from '../../shared/src/text.ts';
import { logStep } from '../../shared/src/redact.ts';
import { fetchTransport, type Transport } from '../../shared/src/transport.ts';
import { readConfig, type Config } from './config.ts';
import { Trail } from './crumbs.ts';
import { createCapture, type Capture } from './errors.ts';
import { INTERNAL, type Internal } from './internal.ts';
import { createFlags, type Flags } from './flags.ts';
import { Gate } from './gate.ts';
import { watchNetwork } from './network.ts';
import { createOutbox, type Outbox } from './outbox.ts';
import { onceLoaded, watchClicks, watchLeave, watchNavigation, watchUncaught } from './page.ts';
import { createRecording, type Recording } from './recording.ts';
import { askSettings, collectOf, collectOfCode } from './settings.ts';
import { Tracer } from './traces.ts';
import type { Fields, Fita, Level, Options } from './types.ts';
import { Visit } from './visit.ts';
import { watchVitals } from './vitals.ts';

/** The parts of a running client. */
type Running = {
	config: Config;
	/** The burst cap on logs (contract/burst.json). */
	burst: Burst;
	outbox: Outbox;
	/** The last steps on the page, for the error. */
	trail: Trail;
	tracer: Tracer;
	recording: Recording;
	flags: Flags;
	capture: Capture;
	/** What the SDK picks up on its own waits here for Fita's answer (`gate.ts`). */
	gate: Gate;
	/** Sends the page's Web Vitals, once. */
	sendVitals: () => void;
};

/** A new client. The package exports a single one (`fita`); the tests create their own. */
export function createClient(
	deps: { transport?: Transport; fetch?: typeof fetch; console?: Console } = {}
): Fita {
	const out = deps.console ?? console;
	const guard = createGuard(out, 'the site');
	const visit = new Visit();
	const cleanups: (() => void)[] = [];
	// the parts stay after `close`: the flags keep answering with what they already know
	let sdk: Running | undefined;
	let closed = false;

	/** The parts, while the SDK is on. */
	const live = () => (closed ? undefined : sdk);
	const ask: typeof fetch = (input, init) => (deps.fetch ?? globalThis.fetch)(input, init);

	/** The SDK's own warn log with what the burst cap dropped, which doesn't count against it. */
	function sayDropped({ service, env, release }: Config, outbox: Outbox, n: number): void {
		guard.warn('burst', `${burstMessage(n)} (burst option). The ones over it don't reach Fita.`);
		outbox.put(
			{
				type: 'log',
				data: {
					service,
					env,
					...(release ? { release } : {}),
					dt: new Date().toISOString(),
					level: 'warn',
					message: burstMessage(n),
					'fita.dropped': n
				}
			},
			LEVELS.warn
		);
	}

	function log(
		level: Level,
		message: unknown,
		fields?: Fields,
		origin?: string,
		at = new Date()
	): void {
		const on = live();
		if (!on || LEVELS[level] < on.config.minLevel) return;
		const { keep, summary } = on.burst.admit(Date.now(), LEVELS[level] >= LEVELS.warn);
		if (summary) sayDropped(on.config, on.outbox, summary);
		if (!keep) return;
		const { service, env, release, policy } = on.config;
		const data = {
			...(isError(fields)
				? // `error('failed', err)`: an error has no fields to spread, and would be lost
					{ error: plainError(fields) }
				: fields && typeof fields === 'object'
					? readFields(fields)
					: {}),
			service,
			env,
			url: location.href,
			dt: at.toISOString(),
			level,
			message: consoleText([message], policy),
			...(release ? { release } : {}),
			...(visit.person && visit.consented ? { user_id: visit.person.id } : {}),
			...on.flags.seen(),
			...(origin ? { logger: origin } : {})
		};
		on.outbox.put({ type: 'log', data }, LEVELS[level]);
	}

	/** `fita.info` and its siblings. */
	const logAt = (level: Level) => (message: string, fields?: Fields) =>
		guard.run(level, undefined, () => log(level, message, fields));

	/**
	 * An Analytics event. `sampled`: subject to the sampling of visits (`sessionSampleRate`); the user and
	 * the exposure to flags are always sent, because the experiment's result counts all of them.
	 */
	function sendEvent(data: Record<string, unknown>, priority = 2, sampled = true): void {
		const on = live();
		if (!on || !visit.consented || (sampled && !visit.sampled(on.config.sessionRate))) return;
		visit.touch();
		on.outbox.put(
			{
				type: 'event',
				data: {
					...data,
					...(visit.person ? { person_id: visit.person.id } : {}),
					visitor_id: visit.visitorId,
					session_id: visit.sessionId,
					env: on.config.env,
					// what waited for Fita's answer (`gate.ts`) keeps the time it happened
					dt: typeof data['dt'] === 'string' ? data['dt'] : new Date().toISOString()
				}
			},
			priority
		);
	}

	/** The page view, read now and sent when Fita lets it (`gate.ts`). */
	const sendPageview = (gate: Gate) => {
		const view = {
			type: 'pageview',
			url: location.href,
			title: document.title,
			referrer: document.referrer,
			dt: new Date().toISOString()
		};
		gate.auto({ kind: 'pageviews' }, () => sendEvent(view));
	};

	/** The Web Vitals of the page the site opened on, sent once, when it goes away (and Fita lets it). */
	function measureVitals(gate: Gate): () => void {
		const landing = location.href;
		const vitals = watchVitals();
		let sent = false;
		cleanups.push(() => vitals.stop());
		return () => {
			const measured = sent ? {} : vitals.read();
			if (Object.keys(measured).length === 0) return;
			sent = true;
			vitals.stop();
			gate.auto({ kind: 'vitals' }, () =>
				sendEvent({ type: 'vitals', vitals: measured, url: landing })
			);
		};
	}

	/** The parts, which do not listen to anything yet. */
	function connect(c: Config, o: Options): Running {
		const trail = new Trail();
		// only with consent, like Analytics, and with the visit
		const tracer: Tracer = new Tracer((spans) => {
			if (!visit.consented) return;
			for (const span of spans) {
				span.attributes['session.id'] = visit.sessionId;
				outbox.put({ type: 'span', data: span }, span.error ? 3 : 1);
			}
		});
		const transport =
			deps.transport ??
			fetchTransport({
				timeoutMs: 10_000,
				keepalive: true,
				...(deps.fetch ? { fetch: deps.fetch } : {})
			});
		const queue = createOutbox(c, transport, guard, () => tracer.setRate(0));
		const burst = createBurst(c.burst);
		const settleBurst = () => {
			const dropped = burst.drain();
			if (dropped) sayDropped(c, queue, dropped);
		};
		// a flush also says what the burst cap dropped until then
		const outbox: Outbox = {
			...queue,
			flush(...args) {
				settleBurst();
				return queue.flush(...args);
			},
			leave() {
				settleBurst();
				queue.leave();
			}
		};
		const recording = createRecording(c, visit, o, guard);
		const flags = createFlags(c, visit, ask, guard, (flag, variant) =>
			sendEvent({ type: 'exposure', flag, variant, url: location.href }, 1, false)
		);
		const capture = createCapture(c, visit, flags, trail, recording, outbox);
		const gate = new Gate(collectOfCode(o));
		return {
			config: c,
			burst,
			outbox,
			trail,
			tracer,
			recording,
			flags,
			capture,
			gate,
			sendVitals: () => {}
		};
	}

	/**
	 * The site's console: what `o.console` and Fita select becomes a log (`gate.ts`); with breadcrumbs, everything
	 * becomes a breadcrumb.
	 */
	function listenConsole({ config: c, trail, gate }: Running, o: Options): () => void {
		const sends = o.console !== false;
		return watchConsole(
			out,
			() => c.crumbs || sends,
			(level, args) =>
				guard.run('console', undefined, () => {
					const message = consoleText(args, c.policy);
					const at = new Date();
					if (c.crumbs)
						trail.add({
							category: 'console',
							level: level === 'warn' ? 'warning' : level,
							message: logStep(message, c.policy)
						});
					if (sends)
						gate.auto({ kind: 'console', level }, () =>
							log(level, message, undefined, 'console', at)
						);
				})
		);
	}

	/** Starts listening to the page. Order matters: the `fetch` patched here is the one that gets the flags and settings. */
	function listen(on: Running, o: Options): void {
		const { config: c, trail, tracer, recording, gate } = on;
		const tracing = o.traces !== false && !c.dryRun;
		const pageviews = o.pageviews !== false;
		if (!tracing) tracer.setRate(0);
		if (c.crumbs) trail.add({ category: 'navigation', data: { to: location.pathname } });
		cleanups.push(listenConsole(on, o));
		if (o.captureUncaught !== false)
			cleanups.push(
				watchUncaught(guard, (error) =>
					gate.auto({ kind: 'errors' }, () => void on.capture(error, false))
				)
			);
		cleanups.push(
			watchNavigation(guard, (from, to) => {
				if (c.crumbs) trail.add({ category: 'navigation', data: { from, to } });
				tracer.begin('navigation');
				if (pageviews) sendPageview(gate);
				recording.navigate();
			}),
			watchNetwork(c, tracer, trail, guard)
		);
		if (c.crumbs || tracing)
			cleanups.push(watchClicks(guard, tracer, c.crumbs ? trail : undefined));
		if (tracing)
			cleanups.push(onceLoaded(() => guard.run('load', undefined, () => tracer.loaded())));
		if (o.vitals !== false) on.sendVitals = measureVitals(gate);
		cleanups.push(
			watchLeave(() => {
				guard.run('vitals', undefined, on.sendVitals);
				// what waited for Fita's answer goes by the code, before the page goes away
				gate.leave();
				on.outbox.leave();
			})
		);
		on.flags.load();
		// every visit asks: what the SDK picks up on its own is chosen in Fita too (contract/browser.json). In development,
		// nothing goes out, and the code applies
		if (c.dryRun) gate.settle(collectOf(o, null));
		else
			cleanups.push(
				askSettings(c, ask, (settings) => {
					// the gate first: if what follows breaks, what waited still goes, by the answer
					gate.settle(collectOf(o, settings?.collect ?? null));
					guard.run('settings', undefined, () => {
						tracer.setRate(tracing ? (settings?.traces ?? 0) : 0);
						recording.settle(settings);
					});
				})
			);
		if (pageviews) sendPageview(gate);
	}

	const api: Fita = {
		init(o) {
			guard.run('init', undefined, () => {
				if (sdk || closed) {
					guard.warn('init:twice', 'fita.init was called again; the first configuration applies.');
					return;
				}
				if (!o || o.enabled === false) return;
				const config = readConfig(o, guard);
				if (!config) return;
				visit.consented = o.consent !== 'pending';
				sdk = connect(config, o);
				visit.load();
				listen(sdk, o);
			});
		},

		debug: logAt('debug'),
		info: logAt('info'),
		warn: logAt('warn'),
		error: logAt('error'),

		captureError: (error, fields) =>
			guard.run('captureError', undefined, () => live()?.capture(error, true, fields)),

		identify(id, traits) {
			guard.run('identify', undefined, () => {
				const pid = cut(personId(id), 128);
				if (!pid) return;
				const known = readTraits(traits);
				const person = { ...known, id: pid };
				// the same user with another plan may get other flags
				const isOther = visit.person?.id !== pid;
				const changed = decisive(visit.person) !== decisive(person);
				visit.person = person;
				const on = live();
				on?.recording.identify(pid);
				sendEvent(
					{
						type: 'identify',
						traits: keptTraits(known, on?.config.keepProperties ?? []),
						url: location.href
					},
					2,
					false
				);
				if (changed) on?.flags.reload(isOther);
			});
		},

		track(event, properties = {}) {
			guard.run('track', undefined, () => {
				if (typeof event !== 'string' || !event) return;
				const isPlain =
					typeof properties === 'object' &&
					properties !== null &&
					attempt(() => !Array.isArray(properties), true);
				sendEvent({
					type: 'event',
					name: cut(event, 200),
					properties: isPlain ? readFields(properties) : properties,
					url: location.href
				});
			});
		},

		flag: (name, fallback) =>
			guard.run('flag', fallback, () => {
				const answer = sdk?.flags.decide(name);
				return answer ? answer.variant === 'on' : fallback;
			}),

		variant: (name, fallback) =>
			guard.run('variant', fallback, () => {
				const answer = sdk?.flags.decide(name);
				return answer ? answer.value || answer.variant : fallback;
			}),

		ready: (timeoutMs = 1000) => sdk?.flags.ready(timeoutMs) ?? Promise.resolve(false),

		consent(granted) {
			guard.run('consent', undefined, () => {
				const on = live();
				if (!on) return;
				if (!granted) {
					visit.forget();
					on.flags.forget();
					on.recording.stop(true);
					on.tracer.drop();
					return;
				}
				if (visit.consented) return;
				visit.consented = true;
				visit.load();
				sendPageview(on.gate);
				on.recording.start();
			});
		},

		async flush(timeoutMs = 2000) {
			const on = sdk;
			if (!on) return true;
			// what the SDK picked up on its own waits for Fita's answer (`gate.ts`), within the same deadline
			const started = Date.now();
			await on.gate.ready(timeoutMs / 2).catch(() => {});
			const left = Math.max(timeoutMs - (Date.now() - started), 1);
			return on.outbox.flush(left).catch(() => false);
		},

		async close(timeoutMs = 2000) {
			if (closed) return true;
			const on = sdk;
			if (on) guard.run('vitals', undefined, on.sendVitals);
			on?.gate.leave();
			on?.recording.close();
			const done = (await on?.outbox.flush(timeoutMs).catch(() => false)) ?? true;
			closed = true;
			on?.outbox.close();
			on?.flags.stop();
			undoAll(cleanups);
			return done;
		}
	};

	const internal: Internal = {
		capture: (error, mechanism, route) =>
			guard.run(mechanism, undefined, () => {
				const on = live();
				on?.gate.auto(
					{ kind: 'errors' },
					() => void on.capture(error, false, undefined, { mechanism, route })
				);
			})
	};
	Object.defineProperty(api, INTERNAL, { value: internal });
	return api;
}
