/**
 * The way out: the last step of everything the app sends. Each product has its own queue (a `429` on logs does not hold
 * back errors), and everything goes through the app's `beforeSend` and through redaction here, in this order. Whatever
 * was not sent stays on the device, and goes on the next launch.
 */

import type { Guard } from '../../shared/src/guard.ts';
import { prepare } from '../../shared/src/outgoing.ts';
import { SavedLane, type SavedLaneOptions } from '../../shared/src/saved-lane.ts';
import type { Transport } from '../../shared/src/transport.ts';
import type { Config } from './config.ts';
import type { Device } from './device.ts';
import type { SendItem } from './types.ts';
import { USER_AGENT } from './version.ts';

const DAY_MS = 24 * 60 * 60_000;
/** The limit of the three queues added up. */
const BUFFER = 5 * 1024 * 1024;
/** The queue is written to the device at most once in this time; before the app stops, it is written right away. */
const SAVE_MS = 1000;

export type Outbox = {
	/**
	 * Sends an item. `priority` decides who leaves a full queue first (the lowest). `toText` writes what is left of it
	 * after redaction.
	 */
	put(item: SendItem, priority: number, toText?: (data: Record<string, unknown>) => string): void;
	/** What was not sent last time (offline, or the app crashed) goes first. */
	restore(): void;
	/** Stores the queues on the device now, if they changed. */
	save: () => void;
	/** Sends everything, waits up to `timeoutMs` and stores what is left. `hold`: the app waits for the answer. */
	flush(timeoutMs: number, hold?: boolean): Promise<boolean>;
	/** Accepts nothing more, and stores what was not sent. */
	close(): void;
};

/** The warning for what Fita rejected. */
function hintOf(status: number, code: string): string {
	if (status === 401) return "the key was rejected; check the project's public key";
	if (status === 403)
		return `rejected (${code}): the plan does not include the product, the workspace is suspended, or the project does not accept the app's logs (in the project's settings)`;
	if (code === 'redirect')
		return `the host answered with a redirect (${status}), which the SDK does not follow; check the host`;
	return `rejected (${status} ${code})`;
}

export function createOutbox(c: Config, send: Transport, device: Device, guard: Guard): Outbox {
	let closed = false;
	let dirty = false;
	let timer: ReturnType<typeof setTimeout> | undefined;

	const lane = (
		what: string,
		share: number,
		o: Pick<SavedLaneOptions, 'send'> & Partial<SavedLaneOptions>
	) =>
		new SavedLane({
			...c.batch,
			maxBuffer: BUFFER * share,
			maxAgeMs: DAY_MS,
			onChange() {
				dirty = true;
				if (!closed) timer ??= setTimeout(() => guard.run('persist', undefined, save), SAVE_MS);
			},
			onRefused: (status, code) =>
				guard.warn(
					`refused:${what}:${status}`,
					`${what}: ${hintOf(status, code)}. What was rejected is not sent again.`
				),
			onDropped: (n) =>
				guard.warn(
					`dropped:${what}`,
					`the ${what} queue is full (offline for a long time?): ${n} items dropped, lowest level first.`
				),
			...o
		});
	const list = (path: string) => (items: string[]) =>
		send({
			url: `${c.host}${path}`,
			headers: {
				authorization: `Bearer ${c.key}`,
				'content-type': 'application/json',
				'user-agent': USER_AGENT
			},
			body: `[${items.join(',')}]`
		});

	const lanes: Record<SendItem['type'], SavedLane> = {
		error: lane('errors', 1 / 5, {
			maxItems: 1,
			intervalMs: 0,
			parallel: 4,
			send: ([item]) =>
				send({
					url: `${c.host}/api/1/envelope/`,
					headers: {
						'content-type': 'application/x-sentry-envelope',
						'x-sentry-auth': `Sentry sentry_version=7, sentry_key=${c.key}, sentry_client=${USER_AGENT}`,
						'user-agent': USER_AGENT
					},
					body: item ?? ''
				})
		}),
		log: lane('logs', 3 / 5, { send: list('/v1/logs') }),
		event: lane('events', 1 / 5, { send: list('/v1/events') })
	};
	/** Each queue, with the name of its file on the device. */
	const all = [
		['queue-errors', lanes.error],
		['queue-logs', lanes.log],
		['queue-events', lanes.event]
	] as const;

	function save(): void {
		clearTimeout(timer);
		timer = undefined;
		if (!dirty) return;
		dirty = false;
		for (const [name, each] of all) {
			const items = each.snapshot();
			const saved = items.length > 0 ? device.write(name, items) : device.remove(name);
			// the disk is full: left for the next time it is stored
			if (!saved) dirty = true;
		}
	}

	return {
		save,
		put(item, priority, toText = JSON.stringify) {
			if (closed) return;
			const data = prepare(item, c, guard);
			if (!data) return;
			if (c.dryRun) guard.print(`(development, not sent) ${item.type}`, data);
			else lanes[item.type].push(toText(data), priority);
		},
		restore() {
			if (!c.dryRun) for (const [name, each] of all) each.restore(device.read(name));
		},
		async flush(timeoutMs, hold = false) {
			const sent = await Promise.all(all.map(([, each]) => each.flush(timeoutMs, hold)));
			guard.run('persist', undefined, save);
			return sent.every(Boolean);
		},
		close() {
			closed = true;
			dirty = true;
			guard.run('persist', undefined, save);
			for (const [, each] of all) each.close();
		}
	};
}
