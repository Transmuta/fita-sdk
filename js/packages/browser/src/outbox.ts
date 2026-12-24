/**
 * The way out: the last step of everything the site sends. Each product has its own queue (a `429` on logs does not hold
 * back errors), and everything goes through the site's `beforeSend` and through redaction here, in this order.
 */

import type { Guard } from '../../shared/src/guard.ts';
import { prepare } from '../../shared/src/outgoing.ts';
import { Lane, type LaneOptions, type Transport } from '../../shared/src/transport.ts';
import type { Config } from './config.ts';
import { otlpBody, toOtlp } from './traces.ts';
import type { SendItem } from './types.ts';
import { VERSION } from './version.ts';

const MAX_BUFFER = 1024 * 1024;
/** Traces are in no hurry: they gather 5 s into a single request, and go earlier if the page goes away. */
const SPANS_MS = 5000;

export type Outbox = {
	/**
	 * Sends an item. `priority` decides who leaves a full queue first (the lowest). `toText` writes what is left of it
	 * after redaction.
	 */
	put(item: SendItem, priority: number, toText?: (data: Record<string, unknown>) => string): void;
	/** The page is going away: one batch from each queue goes now, because after `pagehide` no timer runs. */
	leave(): void;
	flush(timeoutMs: number): Promise<boolean>;
	close(): void;
};

/** `onTracesOff`: the project does not accept this site's traces, and there is no point in measuring them any more. */
export function createOutbox(
	c: Config,
	send: Transport,
	guard: Guard,
	onTracesOff: () => void
): Outbox {
	let logsOff = false;
	let closed = false;

	const lane = (
		what: string,
		o: Pick<LaneOptions, 'send'> & Partial<LaneOptions>,
		onForbidden?: () => void
	) =>
		new Lane({
			...c.batch,
			maxBuffer: MAX_BUFFER,
			onRefused(status, code) {
				// the project did not allow browser logs or traces (or this site): stop sending, without flooding
				// the console
				if (status === 403 && onForbidden) return onForbidden();
				guard.warn(`refused:${what}:${status}`, `${what}: rejected (${status} ${code}).`);
			},
			...o
		});
	const list = (path: string) => (items: string[]) =>
		send({
			url: `${c.host}${path}`,
			// only headers the ingest accepts in the CORS preflight: one more would bring down every request
			headers: { authorization: `Bearer ${c.key}`, 'content-type': 'application/json' },
			body: `[${items.join(',')}]`
		});

	const lanes: Record<SendItem['type'], Lane> = {
		error: lane('errors', {
			maxItems: 1,
			intervalMs: 0,
			// the page's own requests share the browser's six connections per host
			parallel: 4,
			send: ([item]) =>
				send({
					url: `${c.host}/api/1/envelope/`,
					headers: {
						'content-type': 'text/plain;charset=UTF-8',
						'x-sentry-auth': `Sentry sentry_version=7, sentry_key=${c.key}, sentry_client=fita-sh-browser/${VERSION}`
					},
					body: item ?? ''
				})
		}),
		event: lane('events', { send: list('/v1/events') }),
		span: lane(
			'traces',
			{
				intervalMs: Math.max(c.batch.intervalMs, SPANS_MS),
				send: (items) =>
					send({
						// a simple request, with the key in the URL: the first one is usually sent as the page goes away, and
						// there is no time then for the browser's preflight (CORS)
						url: `${c.host}/v1/traces?key=${encodeURIComponent(c.key)}`,
						headers: { 'content-type': 'text/plain' },
						body: otlpBody(items, {
							'service.name': c.service,
							'service.version': c.release,
							'deployment.environment.name': c.env
						})
					})
			},
			onTracesOff
		),
		log: lane('logs', { send: list('/v1/logs') }, () => void (logsOff = true))
	};
	const all = Object.values(lanes);

	return {
		put(item, priority, toText = item.type === 'span' ? toOtlp : JSON.stringify) {
			if (closed || (logsOff && item.type === 'log')) return;
			const data = prepare(item, c, guard);
			if (!data) return;
			if (c.dryRun) guard.print(`(development, not sent) ${item.type}`, data);
			else lanes[item.type].push(toText(data), priority);
		},
		leave() {
			for (const each of all) each.leave();
		},
		async flush(timeoutMs) {
			return (await Promise.all(all.map((each) => each.flush(timeoutMs)))).every(Boolean);
		},
		close() {
			closed = true;
			for (const each of all) each.close();
		}
	};
}
