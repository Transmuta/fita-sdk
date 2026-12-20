/**
 * A chunk of the recording on the wire: the envelope with the events, gzipped, up to 64 KB (the `sendBeacon`
 * limit). Anything over that is split in half until it fits, without changing the order. A single event
 * larger than that (the snapshot of a page with a lot of CSS) goes in a chunk of its own, up to `single`
 * (512 KB, through `fetch`, which does not have the `sendBeacon` limit); above that it is not sent, and the
 * script warns once.
 */

import { wellFormedJson } from '../../shared/src/text.ts';

export type RrwebEvent = { type: number; timestamp: number; data?: unknown };
export type Packed = { events: RrwebEvent[]; body: Uint8Array };
export type Compress = (text: string) => Promise<Uint8Array>;

/** The browser's gzip (`CompressionStream`). */
export async function gzip(text: string): Promise<Uint8Array> {
	const stream = new Blob([text]).stream().pipeThrough(new CompressionStream('gzip'));
	return new Uint8Array(await new Response(stream).arrayBuffer());
}

/**
 * The chunks ready to send, each with its events. `envelope` is the rest of the envelope (the visit, the
 * device, the page); each chunk's `seq` is decided by whoever sends it.
 */
export async function pack(
	envelope: Record<string, unknown>,
	events: RrwebEvent[],
	max: number,
	compress: Compress = gzip,
	single: number = max
): Promise<Packed[]> {
	if (!events.length) return [];
	const body = await compress(wellFormedJson(JSON.stringify({ ...envelope, events })));
	if (body.byteLength <= max) return [{ events, body }];
	if (events.length === 1) return body.byteLength <= single ? [{ events, body }] : [];
	const middle = Math.ceil(events.length / 2);
	return [
		...(await pack(envelope, events.slice(0, middle), max, compress, single)),
		...(await pack(envelope, events.slice(middle), max, compress, single))
	];
}
