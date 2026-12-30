/**
 * Who is using the app and where: the device (the visitor), the visit, the user after `identify` and the screen. With
 * consent, the device and the visit are stored on it; without it, only in memory, and Analytics is not sent.
 */

import type { Traits } from '../../shared/src/person.ts';
import type { Device } from './device.ts';

const VISITOR = 'visitor';
const SESSION = 'session';
/** With the app in the background for this long, the visit ends, and coming back opens another. */
const IDLE_MS = 30 * 60_000;
const ID = /^[a-z0-9]{8,64}$/;

export type Person = { id: string } & Traits;

export class Visit {
	visitorId: string;
	sessionId: string;
	person: Person | null = null;
	/** The current screen, with a slash in front. */
	screen: string | undefined;
	consented: boolean;
	/** When the visit began, in ms. */
	startedAt: number = Date.now();

	private lastSeen = Date.now();
	private readonly device: Device;

	constructor(device: Device, consented: boolean) {
		this.device = device;
		this.consented = consented;
		this.visitorId = device.randomId();
		this.sessionId = device.randomId();
	}

	/** Who the flags answer for: the user, or the device before `identify`. */
	get who(): string {
		return this.person?.id ?? this.visitorId;
	}

	/** Reads or creates the device and the visit in the device's storage. */
	load(): void {
		if (!this.consented) return;
		const now = Date.now();
		const visitor = this.device.read(VISITOR);
		if (typeof visitor === 'string' && ID.test(visitor)) this.visitorId = visitor;
		else this.device.write(VISITOR, this.visitorId);
		const saved = this.device.read(SESSION) as Partial<Record<string, unknown>> | null;
		const { id, started, last } = saved ?? {};
		if (
			typeof id === 'string' &&
			ID.test(id) &&
			typeof last === 'number' &&
			now - last <= IDLE_MS &&
			now >= last
		) {
			this.sessionId = id;
			this.startedAt = typeof started === 'number' ? started : now;
		}
		this.save();
	}

	/** Something happened now: the visit goes on. */
	touch(): void {
		this.lastSeen = Date.now();
	}

	/** The visit goes on, and is stored. */
	save(): void {
		this.touch();
		if (this.consented)
			this.device.write(SESSION, {
				id: this.sessionId,
				started: this.startedAt,
				last: this.lastSeen
			});
	}

	/** The app came back from the background. Returns whether it is another visit. */
	resume(): boolean {
		const now = Date.now();
		const over = now - this.lastSeen > IDLE_MS || now < this.lastSeen;
		if (over) {
			this.sessionId = this.device.randomId();
			this.startedAt = now;
		}
		this.save();
		return over;
	}

	/** Consent was withdrawn: nothing that identifies the device stays on it. */
	forget(): void {
		this.consented = false;
		this.device.remove(VISITOR);
		this.device.remove(SESSION);
	}
}
