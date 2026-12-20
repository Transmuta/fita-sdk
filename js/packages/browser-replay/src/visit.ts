/**
 * The visit's recording on the device (the same as the /v1.js script's): sampled once per visit, the number
 * of each page view and each chunk, and which tab records (one per visit: two tabs on the same timeline would
 * become two pages mixed together). The visit itself (the device, the session, when it started) comes from
 * `@fita-sh/browser`.
 */

import { readJson, writeJson, type Store } from '../../shared/src/store.ts';

export type Visit = { sessionId: string; visitorId: string; startedAt: number; isNew: boolean };
export type Recording = 'record' | 'on_error' | 'off';

const OWNER_STALE_MS = 10_000;
const RECORDING = 'fita_replay';
export const VIEW = 'fita_replay_view';
export const SEQ = 'fita_replay_seq';
const OWNER = 'fita_replay_owner';

/** What is counted: the page view (a chunk belongs to only one) and the chunk. */
export type Counted = typeof VIEW | typeof SEQ;

/**
 * Counts one by one through the visit (0, 1, 2…), and the next page continues the count. With `localStorage` full or
 * blocked, it counts in memory: a repeated number would make Fita store one chunk over another.
 */
export function counter(store: Store, key: Counted, sessionId: string): () => number {
	let last = -1;
	return () => {
		const saved = readJson(store, key) as { s: string; n: number } | null;
		last = Math.max(last, saved?.s === sessionId && saved.n >= 0 ? saved.n : -1) + 1;
		writeJson(store, key, { s: sessionId, n: last });
		return last;
	};
}

/**
 * Record the visit? `record` (sampled), `on_error` (keeps the last minute in memory and only sends it if an
 * error happens) or `off`. Decided once and stored with the visit.
 */
export function decideRecording(
	store: Store,
	sessionId: string,
	rates: { sampleRate: number; onError: number },
	random: () => number = Math.random
): Recording {
	const saved = readJson(store, RECORDING) as { s: string; r: Recording } | null;
	if (saved?.s === sessionId) return saved.r;
	const r: Recording =
		random() < rates.sampleRate ? 'record' : random() < rates.onError ? 'on_error' : 'off';
	writeJson(store, RECORDING, { s: sessionId, r });
	return r;
}

/** A visit with an error starts being recorded, for the rest of it. */
export function promoteRecording(store: Store, sessionId: string): void {
	writeJson(store, RECORDING, { s: sessionId, r: 'record' });
}

/**
 * Does this tab record the visit? The owner does, or whoever arrives when the owner has given no sign for
 * 10 s (a closed tab). Whoever records renews the ownership on every send.
 */
export function claimRecorder(store: Store, sessionId: string, tab: string, now: number): boolean {
	const owner = readJson(store, OWNER) as { s: string; t: string; at: number } | null;
	if (owner?.s === sessionId && owner.t !== tab && now - owner.at <= OWNER_STALE_MS) return false;
	writeJson(store, OWNER, { s: sessionId, t: tab, at: now });
	return true;
}

/**
 * This tab stops recording. The next page in the same tab is another owner: without releasing the ownership, it would
 * wait the 10 s, and on a site with several pages only the first would be recorded.
 */
export function releaseRecorder(store: Store, tab: string): void {
	if ((readJson(store, OWNER) as { t: string } | null)?.t === tab) writeJson(store, OWNER, null);
}
