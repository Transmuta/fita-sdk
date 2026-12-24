/**
 * The way out: the last step of everything that goes to Fita. Each product has its own queue (a `429` on logs doesn't
 * hold up the errors), and logs, errors and events go through the app's `beforeSend` and redaction here, in this
 * order: not even the app's own code can send a password by accident.
 */

import { inspect } from 'node:util';

import { prepare } from '../../shared/src/outgoing.ts';
import { Lane, type LaneOptions, type Transport } from '../../shared/src/transport.ts';
import type { Config } from './config.ts';
import type { Guard } from './guard.ts';
import { USER_AGENT } from './network.ts';
import type { SendItem } from './types.ts';

type Data = Record<string, unknown>;

/** Which queues there are, by what each one carries. */
type Lanes = Record<'log' | 'error' | 'event' | 'spans' | 'metrics', Lane>;

export type Outbox = {
	/**
	 * A log, error or event, through `beforeSend` and redaction. `priority` decides what leaves a full queue first
	 * (the lowest). `toText` writes what is left after redaction.
	 */
	put(item: SendItem, priority: number, toText?: (data: Data) => string): void;
	/** Spans or metrics, already in JSON and already redacted by whoever built them. */
	putReady(what: 'spans' | 'metrics', json: string): void;
	/** A Sentry envelope built by the SDK with nothing of the app's (the check-in), in the errors' queue. */
	putEnvelope(text: string, label: string): void;
	/** How many items haven't gone out yet. */
	pending(): number;
	/** Sends everything and waits up to `timeoutMs` (`hold` and `once` are those of `Lane.flush`). */
	flush(timeoutMs: number, hold: boolean, once: boolean): Promise<boolean>;
	close(): void;
};

/**
 * Fita answers an error only once it is stored, about a second later: one at a time, a burst would still be in the
 * queue when the process ends (contract/sending.json).
 */
const ERRORS_AT_ONCE = 20;

/** The five queues. Errors go one per request and at once, up to `ERRORS_AT_ONCE` together; spans and metrics, inside the OTLP list. */
function createLanes(c: Config, send: Transport, guard: Guard): Lanes {
	const { batch, bufferBytes } = c;
	const bearer = {
		authorization: `Bearer ${c.key.value}`,
		'content-type': 'application/json',
		'user-agent': USER_AGENT
	};
	const list =
		(path: string, open = '[', close = ']') =>
		(items: string[]) =>
			send({
				url: `${c.host}${path}`,
				headers: bearer,
				body: `${open}${items.join(',')}${close}`
			});
	const lane = (what: string, o: Pick<LaneOptions, 'send'> & Partial<LaneOptions>) =>
		new Lane({
			...batch,
			maxBuffer: bufferBytes / 4,
			onRefused: guard.refused(what),
			onDropped: (n) =>
				guard.warn(
					`dropped:${what}`,
					`the ${what} queue is full (is Fita not responding?): ${n} items dropped, lowest level first.`
				),
			...o
		});
	return {
		log: lane('logs', { send: list('/v1/logs'), maxBuffer: bufferBytes }),
		event: lane('events', { send: list('/v1/events') }),
		error: lane('errors', {
			maxItems: 1,
			intervalMs: 0,
			parallel: ERRORS_AT_ONCE,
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
		}),
		spans: lane('traces', {
			maxItems: Math.min(100, batch.maxItems),
			send: list('/v1/traces', '{"resourceSpans":[', ']}')
		}),
		metrics: lane('metrics', {
			maxItems: 20,
			send: list('/v1/metrics', '{"resourceMetrics":[', ']}')
		})
	};
}

export function createOutbox(c: Config, send: Transport, guard: Guard): Outbox {
	const lanes = createLanes(c, send, guard);
	const all = Object.values(lanes);
	let closed = false;

	return {
		put(item, priority, toText = JSON.stringify) {
			if (closed) return;
			const data = prepare(item, c, guard);
			if (!data) return;
			if (c.dryRun)
				guard.print(
					`(development, not sent) ${item.type}`,
					inspect(data, { depth: 4, breakLength: Infinity })
				);
			else lanes[item.type].push(toText(data), priority);
		},
		putReady(what, json) {
			if (!closed) lanes[what].push(json, 1);
		},
		putEnvelope(text, label) {
			if (closed) return;
			if (c.dryRun) guard.print(`(development, not sent) ${label}`);
			else lanes.error.push(text, 3);
		},
		pending: () => all.reduce((sum, lane) => sum + lane.size, 0),
		async flush(timeoutMs, hold, once) {
			const results = await Promise.all(all.map((lane) => lane.flush(timeoutMs, hold, once)));
			return results.every(Boolean);
		},
		close() {
			closed = true;
			for (const lane of all) lane.close();
		}
	};
}
