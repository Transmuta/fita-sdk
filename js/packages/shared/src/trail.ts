/**
 * The breadcrumb trail: the last steps before an error, which go along with it in Sentry's format (`breadcrumbs`).
 * The browser keeps one per page (navigation, clicks, `console`, requests); a server SDK keeps one per request
 * (contract/breadcrumbs.json), never one for the whole process, which would put one user's steps on another's error.
 * Before sending, everything still goes through the SDK's redaction with the rest of the event.
 */

import { hideDriverText } from './driver-text.ts';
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

const MAX_READ = 32 * 1024;

/**
 * The text of a log as a step. What a driver writes in it is hidden first: in one line and cut, a password would lose
 * the `@` that ends it, and Postgres's lines the break that starts them, and the redaction before sending would let
 * them through.
 */
export const logStep = (text: string): string => short(hideDriverText(cut(text, MAX_READ)));

/** The hosts that carry the secret in the path (contract/breadcrumbs.json, `secret_hosts`); `*.` takes the subdomains. */
const SECRET_HOSTS = [
	'hooks.slack.com',
	'discord.com',
	'discordapp.com',
	'api.telegram.org',
	'webhook.office.com',
	'*.webhook.office.com',
	'outlook.office.com'
];
const MIN_MIXED = 16;
const MIN_ANY = 32;
const HIDDEN = '[redacted]';

function secretHost(host: string): boolean {
	return SECRET_HOSTS.some((h) => (h.startsWith('*.') ? host.endsWith(h.slice(1)) : host === h));
}

/** A path segment that can carry a secret (contract/breadcrumbs.json, `secret_segments`). */
function secretSegment(segment: string): boolean {
	if (segment.length >= MIN_ANY) return true;
	if (segment.includes('@') || segment.includes(':') || segment.includes('%40')) return true;
	return segment.length >= MIN_MIXED && /[0-9]/.test(segment) && /[A-Za-z]/.test(segment);
}

export type CleanUrlOptions = { fullPaths?: boolean };

/**
 * An absolute URL as a step carries it: without the query and the fragment (where tokens, emails and searches live)
 * and without the user and password of the address. The path keeps its words and plain numbers, but not what can be
 * a secret: on a webhook or bot host the whole path is hidden, and elsewhere each segment that looks like a token, a
 * key, an e-mail or an id (`fullPaths` keeps the path whole). Another scheme keeps only its name; what can't be read,
 * nothing.
 */
export function cleanUrl(raw: string, options: CleanUrlOptions = {}): string {
	try {
		const url = new URL(raw);
		if (url.protocol !== 'http:' && url.protocol !== 'https:') return url.protocol;
		const origin = `${url.protocol}//${url.host}`;
		if (options.fullPaths) return `${origin}${url.pathname}`;
		if (secretHost(url.hostname))
			return url.pathname === '/' ? `${origin}/` : `${origin}/${HIDDEN}`;
		const path = url.pathname
			.split('/')
			.map((segment) => (secretSegment(segment) ? HIDDEN : segment))
			.join('/');
		return `${origin}${path}`;
	} catch {
		return '';
	}
}
