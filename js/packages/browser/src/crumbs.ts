/**
 * The breadcrumb trail: the last 100 steps on the page (navigation, clicks, `console` and the `fetch` and
 * `XMLHttpRequest` requests), which go along with the error, in Sentry's format (`breadcrumbs`).
 *
 * What the user types never gets in: a click gives the text of the button or link, and nothing else. The
 * URL goes clean, without the query and the `#` (where tokens, emails and searches live), and an element
 * inside `data-fita-block` leaves no text at all. Before sending, everything still goes through the SDK's
 * redaction.
 */

import { cut } from '../../shared/src/text.ts';

export type Crumb = {
	timestamp: number;
	category: string;
	type?: string;
	level?: 'info' | 'warning' | 'error' | 'debug';
	message?: string;
	data?: Record<string, unknown>;
};

const MAX = 100;
const MAX_TEXT = 300;

export class Trail {
	private items: Crumb[] = [];

	add(crumb: Omit<Crumb, 'timestamp'>): void {
		this.items.push({ timestamp: Date.now() / 1000, ...crumb });
		if (this.items.length > MAX) this.items.splice(0, this.items.length - MAX);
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
 * The URL without the query and the `#`: the path, on the site itself; the origin and the path, outside it.
 * Any other scheme (`mailto:`, `tel:`) keeps only the scheme: the rest belongs to the user.
 */
export function cleanUrl(raw: string): string {
	try {
		const url = new URL(raw, location.href);
		if (url.protocol !== 'http:' && url.protocol !== 'https:') return url.protocol;
		return url.origin === location.origin ? url.pathname : `${url.origin}${url.pathname}`;
	} catch {
		return '';
	}
}

const CLICKABLE =
	'a[href], button, summary, [role="button"], [role="link"], [role="menuitem"], [role="tab"], input[type="button"], input[type="submit"], input[type="reset"]';

export type Clicked = { tag: string; text: string; href?: string };

/** The clicked button or link, with its text and destination, or `null` (outside one, or blocked). */
export function clicked(target: EventTarget | null): Clicked | null {
	const node = target as Node | null;
	const start =
		node && node.nodeType === 1
			? (node as Element)
			: ((node?.parentElement ?? null) as Element | null);
	const el = start?.closest?.(CLICKABLE);
	if (!el || el.closest('[data-fita-block]')) return null;
	const tag = el.tagName.toLowerCase();
	let text = '';
	if (el instanceof HTMLInputElement) {
		// in a form button, the value is the label the site wrote, not something typed
		if (['button', 'submit', 'reset'].includes(el.type)) text = el.value;
	} else {
		text = el.textContent ?? '';
	}
	text = short(text || el.getAttribute('aria-label') || el.getAttribute('title') || '', 100);
	const out: Clicked = { tag, text };
	const href = el instanceof HTMLAnchorElement ? el.getAttribute('href') : null;
	if (href) out.href = cleanUrl(href);
	return out;
}
