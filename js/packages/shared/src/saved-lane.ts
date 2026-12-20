/**
 * The phone's queue: without internet, what the SDK sends waits on the device, and goes at the next launch. What is
 * past its maximum age leaves without being sent: Fita would no longer receive it at the right time.
 */

import { Lane, type Item, type LaneOptions } from './transport.ts';

export type SavedLaneOptions = LaneOptions & {
	/** How long an item may wait in the queue. */
	maxAgeMs: number;
	/** The queue changed (an item came in, left or was dropped): time to store it on the device. */
	onChange: () => void;
};

/** An item as stored on the device: the text, the priority and when it entered the queue. */
export type SavedItem = [text: string, priority: number, at: number];

export class SavedLane extends Lane {
	private readonly saved: SavedLaneOptions;

	constructor(options: SavedLaneOptions) {
		super(options);
		this.saved = options;
	}

	/** What is in the queue, to store on the device. */
	snapshot(): SavedItem[] {
		return this.items.map((item) => [item.text, item.priority, item.at]);
	}

	/**
	 * Puts what was stored last time back at the front of the queue (what is past its maximum age is left out) and
	 * schedules a send. Anything that isn't a valid item is ignored.
	 */
	restore(saved: unknown): void {
		if (this.closed || !Array.isArray(saved)) return;
		const back: Item[] = [];
		for (const entry of saved as unknown[]) {
			if (!Array.isArray(entry)) continue;
			const [text, priority, at] = entry as unknown[];
			if (typeof text !== 'string' || typeof priority !== 'number' || typeof at !== 'number')
				continue;
			const item = { text, priority, at };
			if (this.fresh(item)) back.push(item);
		}
		if (back.length === 0) return;
		this.items = [...back, ...this.items];
		this.grow(back.reduce((bytes, item) => bytes + item.text.length, 0));
		this.schedule(0);
	}

	protected override changed(): void {
		this.saved.onChange();
	}

	protected override take(): Item[] {
		this.filter((item) => this.fresh(item));
		return super.take();
	}

	/** Still within the maximum age? The device's clock may have gone back, leaving the item's time in the future. */
	private fresh({ at }: Item): boolean {
		const now = Date.now();
		return now - at <= this.saved.maxAgeMs && at <= now;
	}
}
