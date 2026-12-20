/**
 * What the user did on the page, as facts on the visit's timeline: the click with its position, rage (clicks in a row on
 * the same spot), how many letters were typed in which field (never which ones) and how far the page was scrolled.
 */

import { listen, undoAll } from '../../shared/src/listen.ts';
import { describeTarget, inputLabel, RageDetector, type Target } from './clicks.ts';
import { UNMASK } from './privacy.ts';

/** A Fita fact, which goes into the recording as a custom event. */
export type Fact = Record<string, unknown> & { kind: string };

/** The end of typing: this long without any change in the field. */
const TYPED_MS = 800;
/** Fields you do not type in. */
const NOT_TYPED = ['checkbox', 'radio', 'button', 'submit', 'file'];

function rectOf(r: DOMRect) {
	return {
		x: Math.round(r.x),
		y: Math.round(r.y),
		w: Math.round(r.width),
		h: Math.round(r.height)
	};
}

/** The size of the page and of the window, to place the point on the heatmap. */
function sizes() {
	const { scrollWidth, scrollHeight } = document.documentElement;
	return { pw: scrollWidth, ph: scrollHeight, vw: innerWidth, vh: innerHeight };
}

export class Actions {
	private depth = 0;
	private readonly rage = new RageDetector();
	private rageTarget: (Target & Record<string, unknown>) | null = null;
	private readonly typing = new Map<Element, ReturnType<typeof setTimeout>>();

	private readonly maskText: boolean;
	private readonly fact: (fact: Fact) => void;

	constructor(maskText: boolean, fact: (fact: Fact) => void) {
		this.maskText = maskText;
		this.fact = fact;
	}

	/** Starts listening to the page. Returns how to undo it. */
	watch(): () => void {
		const opts = { capture: true, passive: true };
		const undo = [
			listen(document, 'click', (e: MouseEvent) => this.click(e), opts),
			listen(document, 'input', (e) => this.input(e.target), opts),
			listen(window, 'scroll', () => this.scrolled(), opts)
		];
		this.scrolled();
		return () => {
			undoAll(undo);
			for (const timer of this.typing.values()) clearTimeout(timer);
		};
	}

	/** Rage that ended becomes its fact; `force` sends the one in progress (the page is changing). */
	endRage(force = false): void {
		const ended = this.rage.take(Date.now(), force);
		if (!ended || !this.rageTarget) return;
		this.fact({ kind: 'rage', ...this.rageTarget, ...ended });
		this.rageTarget = null;
	}

	/** The page is changing or closing: the rage in progress and how far it was scrolled. */
	endPage(): void {
		this.endRage(true);
		this.fact({ kind: 'scroll', depth: Math.round(this.depth), ...sizes() });
	}

	/** Another page: scrolling starts from zero. */
	newPage(): void {
		this.depth = 0;
	}

	private click(e: MouseEvent): void {
		const el = e.target;
		if (!(el instanceof Element)) return;
		const { left, top, width, height } = el.getBoundingClientRect();
		const target = {
			...sizes(),
			...describeTarget(el, this.maskText),
			el: rectOf(new DOMRect(left + scrollX, top + scrollY, width, height))
		};
		const at = { x: e.pageX, y: e.pageY };
		const kind = this.rage.add(at.x, at.y, Date.now());
		if (kind === 'click') this.fact({ kind, ...at, ...target });
		else if (kind === 'rage_start') this.rageTarget = target;
	}

	private input(el: EventTarget | null): void {
		if (!(el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement)) return;
		if (NOT_TYPED.includes(el.type)) return;
		clearTimeout(this.typing.get(el));
		this.typing.set(
			el,
			setTimeout(() => {
				this.typing.delete(el);
				this.fact({
					kind: 'input',
					label: inputLabel(el, this.maskText),
					chars: el.value.length,
					unmasked: !!el.closest(UNMASK)
				});
			}, TYPED_MS)
		);
	}

	private scrolled(): void {
		this.depth = Math.max(this.depth, scrollY + innerHeight);
	}
}
