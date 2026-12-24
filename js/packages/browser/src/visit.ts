/**
 * Who is on the page: the device (the visitor), the visit and, after `identify`, the user. With consent, the device and
 * the visit are stored on it; without it, only in memory, and Analytics is not sent.
 */

import type { Traits } from '../../shared/src/person.ts';
import { localStore, randomId, readJson, writeJson } from '../../shared/src/store.ts';

const VISITOR = 'fita_visitor';
const SESSION = 'fita_session';
/** With nothing for this long, the visit ends, and the next page opens another. */
const IDLE_MS = 30 * 60_000;

export type Person = { id: string } & Traits;

export class Visit {
	visitorId: string = randomId();
	sessionId: string = randomId();
	startedAt: number = Date.now();
	/** The visit started on this page. */
	isNew = true;
	consented = true;
	person: Person | null = null;

	/** Who the flags answer for: the user, or the device before `identify`. */
	get who(): string {
		return this.person?.id ?? this.visitorId;
	}

	/** Reads or creates the device and the visit in the device's storage. */
	load(): void {
		if (!this.consented) return;
		const store = localStore();
		const now = Date.now();
		const visitor = readJson(store, VISITOR);
		if (typeof visitor === 'string' && /^[a-z0-9]{8,64}$/.test(visitor)) this.visitorId = visitor;
		else writeJson(store, VISITOR, this.visitorId);
		const last = readJson(store, SESSION) as { id: string; started?: number; last: number } | null;
		if (last && typeof last.id === 'string' && now - last.last <= IDLE_MS) {
			this.sessionId = last.id;
			this.startedAt = typeof last.started === 'number' ? last.started : now;
			this.isNew = false;
		}
		this.touch();
	}

	/** The visit goes on. */
	touch(): void {
		if (this.consented)
			writeJson(localStore(), SESSION, {
				id: this.sessionId,
				started: this.startedAt,
				last: Date.now()
			});
	}

	/** Does the visit go into Analytics? Sampled by its id, so that the whole visit gets the same answer. */
	sampled(rate: number): boolean {
		if (rate >= 1) return true;
		if (!(rate > 0)) return false;
		let hash = 0x811c9dc5;
		for (let i = 0; i < this.sessionId.length; i++) {
			hash ^= this.sessionId.charCodeAt(i);
			hash = Math.imul(hash, 0x01000193) >>> 0;
		}
		return hash / 0x100000000 < rate;
	}

	/** Consent was withdrawn: nothing stays on the device. */
	forget(): void {
		this.consented = false;
		forget(VISITOR);
		forget(SESSION);
	}
}

/** Deletes what is stored under `key` on the device. */
export function forget(key: string): void {
	try {
		localStore()?.removeItem(key);
	} catch {
		// storage blocked by the browser: there is nothing to delete
	}
}
