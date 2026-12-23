/**
 * The breadcrumb trail: the last steps before an error, which go along with it in Sentry's format (`breadcrumbs`).
 * The browser keeps one per page (navigation, clicks, `console`, requests); a server SDK keeps one per request
 * (contract/breadcrumbs.json), never one for the whole process, which would put one user's steps on another's error.
 * Before sending, everything still goes through the SDK's redaction with the rest of the event.
 */

import { cut } from './text.ts';

export type Crumb = {
	timestamp: number;
	category: string;
	type?: string;
	level?: 'info' | 'warning' | 'error' | 'debug';
	message?: string;
	data?: Record<string, unknown>;
};

const MAX_TEXT = 300;

export class Trail {
	private items: Crumb[] = [];
	private readonly max: number;

	constructor(max = 100) {
		this.max = max;
	}

	add(crumb: Omit<Crumb, 'timestamp'>): void {
		this.items.push({ timestamp: Date.now() / 1000, ...crumb });
		if (this.items.length > this.max) this.items.splice(0, this.items.length - this.max);
	}

	values(): Crumb[] {
		return this.items.slice();
	}
}

/** The text without line breaks or extra spaces, up to a limit. */
export function short(text: string, max: number = MAX_TEXT): string {
	const clean = text.replace(/\s+/g, ' ').trim();
	return clean.length > max ? `${cut(clean, max - 1)}…` : clean;
}

/**
 * An absolute URL as a step carries it: without the query and the fragment (where tokens, emails and searches live)
 * and without the user and password of the address. Another scheme keeps only its name; what can't be read, nothing.
 */
export function cleanUrl(raw: string): string {
	try {
		const url = new URL(raw);
		if (url.protocol !== 'http:' && url.protocol !== 'https:') return url.protocol;
		return `${url.protocol}//${url.host}${url.pathname}`;
	} catch {
		return '';
	}
}
