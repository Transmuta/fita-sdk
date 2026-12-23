/**
 * The breadcrumb trail: the last 100 steps on the page (navigation, clicks, `console` and the `fetch` and
 * `XMLHttpRequest` requests), which go along with the error, in Sentry's format (`breadcrumbs`).
 *
 * What the user types never gets in: a click gives the text of the button or link, and nothing else. The
 * URL goes clean, without the query and the `#` (where tokens, emails and searches live), and an element
 * inside `data-fita-block` leaves no text at all. Before sending, everything still goes through the SDK's
 * redaction.
 */

import { cleanUrl as cleanAbsolute, short } from '../../shared/src/trail.ts';

export { short, Trail, type Crumb } from '../../shared/src/trail.ts';

/**
 * The URL without the query and the `#`: the path, on the site itself; the origin and the path, outside it.
 * The path goes through the same rule as the server SDKs (contract/breadcrumbs.json): on a webhook or bot
 * host the whole path is hidden, and elsewhere each segment that looks like a token, a key, an e-mail or an
 * id. Any other scheme (`mailto:`, `tel:`) keeps only the scheme: the rest belongs to the user.
 */
export function cleanUrl(raw: string): string {
	try {
		const url = new URL(raw, location.href);
		const clean = cleanAbsolute(url.href);
		return url.origin === location.origin && clean.startsWith(url.origin)
			? clean.slice(url.origin.length) || '/'
			: clean;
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
