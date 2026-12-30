/**
 * The Fita SDK in React Native (https://fita.sh/docs/sdk). A single object, `fita`, with the project's
 * **public** key: it sends the app's Analytics events, errors and logs, and reads the flags of whoever is
 * using it. It reads no data from Fita.
 *
 * What goes out of here is the same as what goes out of the Android and iOS SDKs: a screen is a `pageview`
 * with its name in `path`, the app launch is the event `app.open` (with `cold` and `start_ms`), every event
 * carries `device: app`, and the visit, the flags and the offline queue stay on the device (up to 5 MB, for
 * up to 24 h).
 *
 * The rules here, the same as in the browser:
 *   - **it never takes the app down.** Every public call swallows its own error, and the internal warning
 *     goes to the console once a minute per subject;
 *   - **the secret key is rejected**: the app's JavaScript ships inside the package, visible to anyone who
 *     opens it;
 *   - **consent:** with `consent: 'pending'`, no Analytics and nothing that identifies the device stored on
 *     it until `fita.consent(true)`. Errors and logs are always sent;
 *   - **the `traceparent` goes only to the targets** in `tracePropagationTargets`: without a target, no
 *     request gets the header;
 *   - **device traces** (the app's start, the screens and the requests) are only sent when someone turns them on in
 *     Fita, and with consent (contract/device_spans.json);
 *   - **the session recording** is another package (`replay`), taken by the native side: from here it only gets whose
 *     visit it is and the errors (contract/device_replay.json);
 *   - **nothing goes out without redaction**, which runs after `beforeSend`.
 *
 * This file only puts the parts together; they are created in `init`. The state stays locked inside them, and
 * a `console.log(fita)` from the app does not show the key.
 */

import { burstMessage, createBurst, type Burst } from '../../shared/src/burst.ts';
import { consoleText, watchConsole } from '../../shared/src/console.ts';
import { createGuard } from '../../shared/src/guard.ts';
import { plainError } from '../../shared/src/error-details.ts';
import { undoAll } from '../../shared/src/listen.ts';
import { LEVELS } from '../../shared/src/options.ts';
import { decisive, keptTraits, personId, readTraits } from '../../shared/src/person.ts';
import { isError, messageOf, readFields } from '../../shared/src/safe.ts';
import { cut, wellFormedJson } from '../../shared/src/text.ts';
import type { Transport } from '../../shared/src/transport.ts';
import { createApp, type App } from './app.ts';
import { readConfig, readHost, readKey, type Config } from './config.ts';
import { createDevice, type Device } from './device.ts';
import { createCapture, type Capture } from './errors.ts';
import { createFlags, type Flags } from './flags.ts';
import { parseObject, type DeviceInfo, type NativeFita, type NativeOptions } from './native.ts';
import { watchNavigation } from './navigation.ts';
import { createOutbox, type Outbox } from './outbox.ts';
import { nativeTransport } from './response.ts';
import { createTracing, type Tracing, type TracingGlobals } from './tracing.ts';
import type { AppStateLike, Fields, Fita, Level, Options, Replay } from './types.ts';
import { watchErrors, watchRejections, type ErrorGlobals } from './uncaught.ts';
import { Visit } from './visit.ts';

/** The system's name on a span (`os_names` in contract/device_spans.json). */
const SYSTEMS: Record<string, string | undefined> = { android: 'Android', ios: 'iOS' };

/** The parts of a running client. */
type Running = {
	config: Config;
	/** The burst cap on logs (contract/burst.json). */
	burst: Burst;
	device: Device;
	visit: Visit;
	outbox: Outbox;
	flags: Flags;
	app: App;
	capture: Capture;
	tracing: Tracing;
	/** With its native half in the app, and something to send. */
	replay: Replay | undefined;
};

/** The text without half characters, for the native side: `toWellFormed`, which not every Hermes has. */
const wellFormed = (text: string) => JSON.parse(wellFormedJson(JSON.stringify(text))) as string;

/** A new client. The package exports a single one (`fita`); the tests create their own. */
export function createClient(deps: {
	native: NativeFita | null;
	appState?: AppStateLike | undefined;
	console?: Console;
	global?: TracingGlobals & ErrorGlobals;
	transport?: Transport;
}): Fita {
	const out = deps.console ?? console;
	const g: TracingGlobals & ErrorGlobals = deps.global ?? globalThis;
	const guard = createGuard(out);
	/** The `console.warn` from before the capture. */
	const plainWarn = out.warn;
	const cleanups: (() => void)[] = [];
	// the parts stay after `close`: the flags keep answering with what they already know
	let sdk: Running | undefined;
	let initialized = false;
	let closed = false;

	/** The parts, while the SDK is on. */
	const live = () => (closed ? undefined : sdk);

	function sendEvent(data: Record<string, unknown>, priority = 2): void {
		const on = live();
		if (!on?.visit.consented) return;
		const { visit, config, outbox } = on;
		visit.touch();
		outbox.put(
			{
				type: 'event',
				data: {
					...(visit.screen ? { path: visit.screen } : {}),
					...data,
					...(visit.person ? { person_id: visit.person.id } : {}),
					visitor_id: visit.visitorId,
					session_id: visit.sessionId,
					env: config.env,
					dt: new Date().toISOString(),
					device: 'app'
				}
			},
			priority
		);
	}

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

	function log(level: Level, message: unknown, fields?: Fields, origin?: string): void {
		const on = live();
		if (!on || LEVELS[level] < on.config.minLevel) return;
		const { keep, summary } = on.burst.admit(Date.now(), LEVELS[level] >= LEVELS.warn);
		if (summary) sayDropped(on.config, on.outbox, summary);
		if (!keep) return;
		const { service, env, release, policy } = on.config;
		const { screen, person } = on.visit;
		const data = {
			...(isError(fields)
				? // `error('failed', err)`: an error has no fields to spread, and would be lost
					{ error: plainError(fields) }
				: fields && typeof fields === 'object'
					? readFields(fields)
					: {}),
			service,
			env,
			...(release ? { release } : {}),
			...(screen ? { screen } : {}),
			...(person ? { user_id: person.id } : {}),
			...on.flags.seen(),
			dt: new Date().toISOString(),
			level,
			message: consoleText([message], policy),
			...(origin ? { logger: origin } : {})
		};
		on.outbox.put({ type: 'log', data }, LEVELS[level]);
	}

	/** `fita.info` and its siblings. */
	const logAt = (level: Level) => (message: string, fields?: Fields) =>
		guard.run(level, undefined, () => log(level, message, fields));

	/** What a native crash carries from the JavaScript side: the variants already read and the screen. */
	function shareContext(): void {
		const on = live();
		if (!on) return;
		const { screen } = on.visit;
		const tags = { ...on.flags.seen(), ...(screen ? { screen } : {}) };
		on.device.call(undefined, (n) => n.setContext(wellFormedJson(JSON.stringify({ tags }))));
	}

	/** Tells the session recording something. It is another package: a defect in it stays there. */
	function record(tell: (replay: Replay) => void): void {
		const replay = live()?.replay;
		if (!replay) return;
		try {
			tell(replay);
		} catch (error) {
			guard.warn('replay', `the session recording failed, the app carries on: ${messageOf(error)}`);
		}
	}

	/** Whose visit the recording belongs to. Without consent, nobody's. */
	const shareVisit = () =>
		record((replay) => {
			const { consented, visitorId, sessionId, startedAt } = sdk!.visit;
			replay.visit(consented ? { visitorId, sessionId, startedAt } : null);
		});

	/** The parts, which do not listen to anything yet. */
	function connect(
		c: Config,
		native: NativeFita,
		device: Device,
		info: DeviceInfo,
		visit: Visit,
		replay: Replay | undefined
	): Running {
		const tracing: Tracing = createTracing(c, visit, device, g, guard, () => outbox);
		const queue = createOutbox(c, deps.transport ?? nativeTransport(native), device, guard, {
			os: SYSTEMS[info.os ?? ''],
			onTracesOff: tracing.off
		});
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
			}
		};
		const flags = createFlags(c, visit, device, guard, {
			onSeen: shareContext,
			onExposure: (flag, variant) => sendEvent({ type: 'exposure', flag, variant }, 1)
		});
		const app = createApp(visit, info, outbox, guard, sendEvent, shareContext, shareVisit);
		const capture = createCapture(c, visit, flags, device, info, outbox, (message, where) =>
			record((r) => r.failed(message, where))
		);
		return { config: c, burst, device, visit, outbox, flags, app, capture, tracing, replay };
	}

	/**
	 * Starts the native SDK, for crashes in native code and for the session recording. It also tells the module where
	 * requests may go: with none of the two, the call goes without the key, and only the host applies.
	 */
	function startNative({ config, device, replay }: Running, crashes: boolean): void {
		const { key, host, env, service, release } = config;
		const options: NativeOptions = {
			key: crashes || replay ? key : '',
			...(crashes ? {} : { crashes }),
			host,
			env,
			service,
			release
		};
		device.call(false, (n) => n.startNative(wellFormedJson(JSON.stringify(options))));
	}

	/** Starts listening to the app. */
	function listen(on: Running, o: Options): void {
		const { config: c, outbox, app, tracing } = on;
		const wants = (level: Level) =>
			o.console !== false && (o.console === 'all' || LEVELS[level] >= LEVELS.warn);
		cleanups.push(
			watchConsole(out, wants, (level, args) =>
				guard.run('console', undefined, () =>
					log(level, consoleText(args, c.policy), undefined, 'console')
				)
			)
		);
		if (o.captureUncaught !== false) {
			const uncaught = {
				capture: (error: unknown, type: string) =>
					guard.run(type, undefined, () => void live()?.capture(error, { type, handled: false })),
				save: () => guard.run('persist', undefined, outbox.save),
				flush: (timeoutMs: number) => outbox.flush(timeoutMs, true)
			};
			cleanups.push(watchErrors(g, uncaught));
			watchRejections(g, uncaught, (message) => plainWarn.call(out, message));
		}
		cleanups.push(tracing.watch(deps.appState));
		cleanups.push(app.watch(deps.appState));
		on.flags.load();
		if (o.navigation && typeof o.navigation === 'object')
			cleanups.push(
				watchNavigation(o.navigation, guard, (name) => live() && app.show(name), tracing.drawing)
			);
		// without React Navigation, the launch goes out right after init
		else setTimeout(() => guard.run('appOpen', undefined, app.open), 0);
	}

	function start(o: Options): void {
		const key = readKey(o, guard);
		if (!key) return;
		const { native } = deps;
		if (!native) {
			guard.warn(
				'init:native',
				"Fita's native module is not in the app (the app was not rebuilt after installing the package, or it uses React Native's old architecture): the SDK does not start."
			);
			return;
		}
		const host = readHost(o, key, guard);
		if (!host) return;
		const device = createDevice(native, guard);
		const info = parseObject<DeviceInfo>(
			device.call('', (n) => n.info()),
			{}
		);
		const config = readConfig(o, key, host, info, guard);
		const visit = new Visit(device, o.consent !== 'pending');
		const replay = o.replay && o.replay.isHere && !config.dryRun ? o.replay : undefined;
		sdk = connect(config, native, device, info, visit, replay);
		sdk.outbox.restore();
		visit.load();
		if (!config.dryRun) startNative(sdk, o.nativeCrashes !== false);
		// the visit first: nothing is recorded before the user may be
		shareVisit();
		record((r) => r.start());
		listen(sdk, o);
	}

	return {
		init(o) {
			guard.run('init', undefined, () => {
				if (initialized || closed) {
					guard.warn('init:twice', 'fita.init was called again; the first configuration applies.');
					return;
				}
				initialized = true;
				if (o && o.enabled !== false) start(o);
			});
		},

		debug: logAt('debug'),
		info: logAt('info'),
		warn: logAt('warn'),
		error: logAt('error'),

		captureError(error, fields) {
			if (error == null) return undefined;
			return guard.run('captureError', undefined, () =>
				live()?.capture(error, { type: 'generic', handled: true }, fields)
			);
		},

		identify(id, traits) {
			guard.run('identify', undefined, () => {
				const on = live();
				if (!on) return;
				const pid = cut(personId(id), 128);
				if (!pid) return;
				const known = readTraits(traits);
				// what is not text is left out
				for (const name of ['email', 'company'] as const)
					if (typeof known[name] !== 'string') delete known[name];
				const person = { ...known, id: pid };
				// the same user with another plan may get other flags
				const isOther = on.visit.person?.id !== pid;
				const changed = decisive(on.visit.person) !== decisive(person);
				on.visit.person = person;
				on.device.call(undefined, (n) => n.identify(wellFormed(pid)));
				sendEvent({ type: 'identify', traits: keptTraits(known, on.config.keepProperties) });
				if (changed) on.flags.reload(isOther);
			});
		},

		track(event, properties) {
			guard.run('track', undefined, () => {
				if (typeof event !== 'string' || !event) return;
				sendEvent({
					type: 'event',
					name: cut(event, 200),
					properties: properties && typeof properties === 'object' ? readFields(properties) : {}
				});
			});
		},

		screen(name) {
			guard.run('screen', undefined, () => live()?.app.show(name));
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
					on.visit.forget();
					shareVisit();
					on.flags.forget();
					on.tracing.consent(false);
				} else if (!on.visit.consented) {
					on.visit.consented = true;
					on.visit.load();
					shareVisit();
					on.app.showAgain();
					on.tracing.consent(true);
				}
			});
		},

		flush: (timeoutMs = 2000) =>
			live()
				?.outbox.flush(timeoutMs, true)
				.catch(() => false) ?? Promise.resolve(false),

		async close(timeoutMs = 2000) {
			if (closed) return true;
			const on = sdk;
			// the recording stops now, and not after what is waiting has left
			record((replay) => replay.off());
			const done = (await on?.outbox.flush(timeoutMs, true).catch(() => false)) ?? true;
			closed = true;
			on?.outbox.close();
			on?.flags.stop();
			undoAll(cleanups.reverse());
			on?.device.call(undefined, (n) => n.close());
			return done;
		}
	};
}
