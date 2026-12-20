/**
 * What the recording hides in the browser, with Sentry's default: every form field, always; all the page's
 * text, replacing each letter with `*` and keeping the spaces (the page keeps its layout), except inside
 * `data-fita-unmask`; and all media (images, video, audio, `svg`, `canvas`, `iframe`) becomes a block of the
 * same size, like `data-fita-block`. The tag turns off the text (`data-mask-text="false"`) and the media
 * (`data-block-media="false"`); fields stay hidden.
 *
 * rrweb hides what the user sees typed, but lets the rest of the field through (`hidden`, `checkbox`, `radio`, `file`
 * and any type it does not know) and every attribute: `cleaner` closes what is missing, in each of its events, before
 * storing. And the text the site made visible goes through the same redaction as the logs, with the site's `redact`
 * option: a card number, a CPF or a token written on the page is not sent.
 */

import { REDACTED, redactText, type Policy } from '../../shared/src/redact.ts';
import type { RrwebEvent } from './chunks.ts';

export const UNMASK = '[data-fita-unmask]';
const BLOCK = '[data-fita-block]';
const MEDIA = 'img,image,picture,video,audio,svg,canvas,iframe,object,embed,map';

/** The text with each letter replaced by `*`, except inside `data-fita-unmask`. */
export function maskTextFn(text: string, element: HTMLElement | Element | null): string {
	if (element?.closest(UNMASK)) return text;
	return text.replace(/\S/gu, '*');
}

/** The privacy options of rrweb's `record`. */
export function privacyOptions({
	maskText,
	blockMedia
}: {
	maskText: boolean;
	blockMedia: boolean;
}): {
	maskAllInputs: boolean;
	maskInputOptions: { password: boolean };
	maskTextSelector?: string;
	maskTextFn?: (text: string, element: HTMLElement | Element | null) => string;
	blockSelector: string;
} {
	// without text masking, the options are left out (and not set to undefined), as rrweb requires
	return {
		maskAllInputs: true,
		maskInputOptions: { password: true },
		...(maskText ? { maskTextSelector: '*', maskTextFn } : {}),
		blockSelector: blockMedia ? `${BLOCK},${MEDIA}` : BLOCK
	};
}

type Attributes = Record<string, unknown>;
/** A node of rrweb's snapshot, with only what gets redacted. */
type Snapshot = {
	id: number;
	type: number;
	attributes?: Attributes;
	textContent?: string;
	childNodes?: Snapshot[];
};
/** The `data` of the events that get redacted, by type. */
type Data = {
	href?: unknown;
	node: Snapshot;
	source: number;
	adds: { node: Snapshot }[];
	texts: { id: number; value: string | null }[];
	attributes: { id: number; attributes: Attributes }[];
	text: string;
};

// rrweb's types (`EventType`, `IncrementalSource` and `NodeType`)
const FULL_SNAPSHOT = 2;
const INCREMENTAL = 3;
const META = 4;
const MUTATION = 0;
const INPUT = 5;
const COMMENT = 5;

const FIELD = /^(INPUT|TEXTAREA|SELECT)$/;
/** Their `value` is the label the site wrote, not something typed. */
const BUTTON = /^(button|image|reset|submit)$/;
/** The page's layout: without them, a `redact: ['id']` would hide `width` (it contains `id`) and break the video. */
const DRAWING = /^(class|style|id|width|height|rr_\w+)$/;
/** The attributes the page shows as text. */
const TEXTUAL = /^(alt|aria-label|label|placeholder|title)$/;
/**
 * The ones that carry the site's data, and not the page's layout (`style`, `src`, the `points` of an `svg`), which
 * redaction would ruin.
 */
const WRITTEN = /^(aria-|data-|on)|^(action|content|formaction|value)$/;

/**
 * Redacts an rrweb event, in place. `nodeOf` finds the element by the id rrweb gave it: an attribute change does not say
 * which field it belongs to.
 */
export function cleaner(
	{ maskText, policy }: { maskText: boolean; policy: Policy },
	nodeOf: (id: number) => Node | null
): (event: RrwebEvent) => void {
	const visible = (text: string, el: Element | null) =>
		redactText(maskText ? maskTextFn(text, el) : text, policy);

	function cleanAttribute(el: Element | null, name: string, value: string): string {
		const tag = el?.tagName.toUpperCase() ?? '';
		if (name === 'value' && (!el || FIELD.test(tag)))
			return BUTTON.test((el as HTMLInputElement | null)?.type ?? '')
				? visible(value, el)
				: '*'.repeat(value.length);
		// `data-token`, and `<meta name="csrf-token" content="…">`
		const named = tag === 'META' && name === 'content' ? (el?.getAttribute('name') ?? '') : name;
		if (!DRAWING.test(named) && policy.isSecretName(named)) return REDACTED;
		if (TEXTUAL.test(name)) return visible(value, el);
		return WRITTEN.test(name) || (name === 'href' && tag === 'A')
			? redactText(value, policy)
			: value;
	}

	function cleanAttributes(id: number, attributes: Attributes): void {
		const el = nodeOf(id) as Element | null;
		for (const [name, value] of Object.entries(attributes))
			if (typeof value === 'string') attributes[name] = cleanAttribute(el, name, value);
	}

	/** The text of a node; the one inside `<style>` is the page's layout, and stays. */
	const cleanText = (id: number, text: string) =>
		nodeOf(id)?.parentElement?.tagName === 'STYLE' ? text : redactText(text, policy);

	function cleanNode(node: Snapshot): void {
		if (node.attributes) cleanAttributes(node.id, node.attributes);
		else if (node.textContent)
			node.textContent = node.type === COMMENT ? '' : cleanText(node.id, node.textContent);
		node.childNodes?.forEach(cleanNode);
	}

	return ({ type, data }) => {
		const d = data as Data;
		if (type === META && typeof d.href === 'string') d.href = redactText(d.href, policy);
		else if (type === FULL_SNAPSHOT) cleanNode(d.node);
		else if (type === INCREMENTAL && d.source === MUTATION) {
			for (const { node } of d.adds) cleanNode(node);
			for (const text of d.texts) if (text.value) text.value = cleanText(text.id, text.value);
			for (const { id, attributes } of d.attributes) cleanAttributes(id, attributes);
		} else if (type === INCREMENTAL && d.source === INPUT) d.text = '*'.repeat(d.text.length);
	};
}
