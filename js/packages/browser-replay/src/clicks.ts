/**
 * What the heatmap and the visit's timeline keep from a click: the target's short selector (to group the
 * clicks on the same button), its text (only for buttons and links, up to 80 letters, never the value of a
 * field; nothing inside `data-fita-block`), whether it responds to clicks, and rage (3 clicks or more within
 * 1 s, in a 30 px radius). With the page's text hidden (the default), the target's text and the field's
 * label go as asterisks, like on the page, except inside `data-fita-unmask` (`unmasked`, which the server
 * respects).
 */

import { isSecretParam, REDACTED, redactText, type Policy } from '../../shared/src/redact.ts';
import { cut } from '../../shared/src/text.ts';
import { maskTextFn, UNMASK } from './privacy.ts';

const LIVE =
	'a[href],button,input,select,textarea,label,summary,[role="button"],[role="link"],[role="tab"],[role="menuitem"],[onclick],[contenteditable="true"]';
const TEXT_OF = 'a,button,[role="button"],[role="link"],[role="tab"],[role="menuitem"],summary';
const LABEL_MAX = 80;

export type Target = { sel: string; label: string; live: boolean; unmasked: boolean };

function part(el: Element): string {
	const tag = el.tagName.toLowerCase();
	if (el.id && /^[A-Za-z][\w-]{0,40}$/.test(el.id)) return `${tag}#${el.id}`;
	const classes = Array.from(el.classList)
		.filter((c) => /^[A-Za-z][\w-]{0,30}$/.test(c) && !/^svelte-/.test(c))
		.slice(0, 2);
	return classes.length ? `${tag}.${classes.join('.')}` : tag;
}

/** The short selector: the target and up to two above it, stopping at the first one with an id. */
function selector(el: Element): string {
	const parts = [part(el)];
	let node = el.parentElement;
	while (
		node &&
		parts.length < 3 &&
		!parts[0]!.includes('#') &&
		node !== document.body &&
		node !== document.documentElement
	) {
		parts.unshift(part(node));
		if (node.id) break;
		node = node.parentElement;
	}
	// with an id, the target alone is already unique
	const withId = parts.findLastIndex((p: string) => p.includes('#'));
	return parts.slice(withId === -1 ? 0 : withId).join(' > ');
}

function text(value: string | null | undefined): string {
	return cut((value ?? '').replace(/\s+/g, ' ').trim(), LABEL_MAX);
}

/** The click's target: the closest element to the point of the click that responds to it, or the element itself. */
export function describeTarget(from: Element, maskText = false): Target {
	const live = from.closest(LIVE);
	const el = live ?? from;
	const blocked = !!el.closest('[data-fita-block]');
	const textual = el.closest(TEXT_OF);
	const label =
		blocked || !textual
			? ''
			: text(
					textual.getAttribute('aria-label') ||
						(textual as HTMLElement).innerText ||
						textual.textContent
				);
	const unmasked = !!el.closest(UNMASK);
	return {
		sel: selector(el),
		label: maskText ? maskTextFn(label, el) : label,
		live: !!live,
		unmasked
	};
}

/** A field's label, for the timeline ("typed in “Your email”"): never the value. */
export function inputLabel(el: Element, maskText = false): string {
	if (el.closest('[data-fita-block]')) return '';
	const label = fieldLabel(el);
	return maskText ? maskTextFn(label, el) : label;
}

/** The text of the `<label>`, without what is in the fields inside it: the text of a `<textarea>` is its value. */
function labelText(label: Element | null | undefined): string {
	const copy = label?.cloneNode(true) as Element | undefined;
	copy?.querySelectorAll('textarea,select').forEach((field) => field.remove());
	return text(copy?.textContent);
}

function fieldLabel(el: Element): string {
	const id = el.getAttribute('id');
	return (
		text(el.getAttribute('aria-label')) ||
		labelText(id ? document.querySelector(`label[for="${CSS.escape(id)}"]`) : null) ||
		labelText(el.closest('label')) ||
		text(el.getAttribute('placeholder') || el.getAttribute('name'))
	);
}

type Hit = { x: number; y: number; t: number };

/**
 * Rage: the third click within 1 s, in a 30 px radius of the first, starts it; the following ones add up.
 * `take` closes it 1 s after the last click, with the total.
 */
export class RageDetector {
	private hits: Hit[] = [];
	private burst: { n: number; x: number; y: number; last: number } | null = null;

	add(x: number, y: number, t: number): 'click' | 'rage_start' | 'rage_more' {
		if (
			this.burst &&
			t - this.burst.last <= 1_000 &&
			Math.hypot(x - this.burst.x, y - this.burst.y) <= 30
		) {
			this.burst.n += 1;
			this.burst.last = t;
			return 'rage_more';
		}
		this.hits = [
			...this.hits.filter((h) => t - h.t <= 1_000 && Math.hypot(x - h.x, y - h.y) <= 30),
			{ x, y, t }
		];
		if (this.hits.length >= 3) {
			this.burst = { n: this.hits.length, x, y, last: t };
			this.hits = [];
			return 'rage_start';
		}
		return 'click';
	}

	/**
	 * Rage that ended (1 s without a click), or `null`. `force`: the page is changing or closing, and the rage
	 * in progress goes now, otherwise it would be left for the next page, or for none.
	 */
	take(now: number, force = false): { n: number; x: number; y: number } | null {
		if (!this.burst || (!force && now - this.burst.last <= 1_000)) return null;
		const { n, x, y } = this.burst;
		this.burst = null;
		return { n, x, y };
	}
}

/** The URL of a request for the timeline: without the site's own origin, and redacted like the logs. */
export function safeUrl(raw: string, origin: string, policy: Policy): string {
	try {
		const url = new URL(raw, origin);
		const query = Array.from(
			url.searchParams.entries(),
			([k, v]) => `${k}=${isSecretParam(k) ? REDACTED : v}`
		).join('&');
		const base = url.origin === origin ? url.pathname : url.origin + url.pathname;
		return cut(redactText(query ? `${base}?${query}` : base, policy), 500);
	} catch {
		return '';
	}
}
