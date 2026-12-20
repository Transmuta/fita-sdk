/**
 * Sending the recording: what was gathered goes in chunks of up to 64 KB, with the envelope (the visit, the page and who
 * is on it). When the page changes, closes or goes away, it goes right away and without gzip through `sendBeacon`, which
 * the browser delivers even after leaving the page.
 */

import { wellFormedJson } from '../../shared/src/text.ts';
import { gzip, pack, type RrwebEvent } from './chunks.ts';

const MAX_BODY = 64 * 1024;
/** The snapshot alone, through `fetch` (`sendBeacon` carries no more than 64 KB). */
const MAX_SNAPSHOT = 512 * 1024;

type Envelope = Record<string, unknown>;

/** Sends the events. `final`: the page is changing, closing or leaving the screen. */
export type Sender = (events: RrwebEvent[], envelope: Envelope, final: boolean) => void;

export function createSender(
	endpoint: string,
	/** The number of the visit's next chunk. */
	nextChunk: () => number,
	warn: (message: string, error?: unknown) => void
): Sender {
	/** One request at a time, so that the chunks arrive in order. */
	let sending: Promise<void> = Promise.resolve();
	let tooLarge = false;

	/** Right away, without waiting for gzip. `false` when it did not fit or the browser refused: it goes the usual way. */
	function beacon(events: RrwebEvent[], envelope: Envelope): boolean {
		const draft = JSON.stringify({ ...envelope, seq: 9_999, events });
		if (draft.length > MAX_BODY) return false;
		const text = wellFormedJson(JSON.stringify({ ...envelope, seq: nextChunk(), events }));
		try {
			return navigator.sendBeacon(endpoint, new Blob([text], { type: 'text/plain' }));
		} catch {
			return false;
		}
	}

	async function post(events: RrwebEvent[], envelope: Envelope, keepalive: boolean): Promise<void> {
		const seq = nextChunk();
		for (const chunk of await pack({ ...envelope, seq }, events, MAX_BODY, gzip, MAX_SNAPSHOT)) {
			// `keepalive` keeps a page change from cutting the request halfway; it carries no more than 64 KB
			// (adding up the ones in flight), and whatever does not fit goes without it.
			const send = (keep: boolean) =>
				fetch(endpoint, {
					method: 'POST',
					body: chunk.body as BodyInit,
					keepalive: keep,
					credentials: 'omit'
				});
			const keep = keepalive && chunk.body.byteLength <= MAX_BODY;
			await send(keep).catch((error: unknown) => {
				if (keep) return send(false);
				throw error;
			});
		}
	}

	async function sendAll(events: RrwebEvent[], envelope: Envelope, final: boolean): Promise<void> {
		// the slack is for the `seq`, which goes in later
		const chunks = await pack(envelope, events, MAX_BODY - 256, gzip, MAX_SNAPSHOT - 256);
		const fit = chunks.reduce((count, chunk) => count + chunk.events.length, 0);
		if (fit < events.length && !tooLarge) {
			tooLarge = true;
			warn('the page is too large to record (the snapshot is over 512 KB compressed).');
		}
		for (const chunk of chunks) await post(chunk.events, envelope, final);
	}

	return (events, envelope, final) => {
		if (final && beacon(events, envelope)) return;
		sending = sending
			.then(() => sendAll(events, envelope, final))
			.catch((error: unknown) => warn('could not send the session replay.', error));
	};
}
