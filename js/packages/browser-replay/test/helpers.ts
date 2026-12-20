// What the recording tests share: a page, the real rrweb in it and everything that would go out to the network.
import { expect, vi } from 'vitest';

import { replay, type ReplayContext, type ReplayHandle, type ReplayOptions } from '../src/index.ts';

export type Chunk = Record<string, unknown> & {
	seq: number;
	view: number;
	events: { type: number; data: { tag?: string; payload?: Record<string, unknown> } }[];
};

// happy-dom does not put `textContent` on `Node`, nor does it have `DOMTokenList`, which every browser has: without
// them, rrweb would record every text as empty, and the test would pass without proving anything.
function completeDom(): void {
	const w = window as unknown as Record<string, unknown>;
	w['DOMTokenList'] ??= document.createElement('p').classList.constructor;
	const proto = Node.prototype as Node & { __complete?: boolean };
	if (proto.__complete) return;
	proto.__complete = true;
	Object.defineProperty(proto, 'textContent', {
		configurable: true,
		get(this: Node): string {
			if (this.nodeValue !== null) return this.nodeValue;
			return Array.from(this.childNodes, (child) => child.textContent ?? '').join('');
		}
	});
	// rrweb looks up the browser's original methods in an iframe, which happy-dom does not open: without it, it uses
	// the page's
	const create = document.createElement.bind(document);
	document.createElement = (tag: string) => {
		if (tag === 'iframe') throw new DOMException('no iframe', 'NotSupportedError');
		return create(tag);
	};
}

export function openPage(url: string): void {
	completeDom();
	(window as unknown as { happyDOM: { setURL(url: string): void } }).happyDOM.setURL(url);
	localStorage.clear();
	document.body.innerHTML = '';
	document.title = '';
}

/** The JSON that went out, with the texts as the page wrote them. */
export const text = (sent: string): string => sent.replace(/\\"/g, '"');

/** The URL of a request, as the browser reads it. */
export const urlOf = (input: RequestInfo | URL): string =>
	new URL(input instanceof Request ? input.url : input, location.href).href;

/** The page being recorded, with its fake network. */
export class Site {
	private static count = 0;
	/** One host per test: a request left behind by the previous test does not land in this one. */
	readonly host: string = `https://in-br.fita.sh/${++Site.count}`;
	/** What went out, in order, through `sendBeacon` or `fetch`. */
	sent: { via: 'beacon' | 'fetch'; keepalive: boolean; chunk: Promise<Chunk> }[] = [];
	warnings: string[] = [];
	beacon: () => boolean = () => true;
	answer: () => Promise<Response> = async () => new Response('ok');
	private handles: ReplayHandle[] = [];
	private readonly fetch = window.fetch;

	constructor() {
		for (const method of ['warn', 'error'] as const)
			vi.spyOn(console, method).mockImplementation(() => {});
		navigator.sendBeacon = (_url, body) => {
			const taken = this.beacon();
			const chunk = (body as Blob).text().then((json) => JSON.parse(json) as Chunk);
			if (taken) this.sent.push({ via: 'beacon', keepalive: false, chunk });
			return taken;
		};
		window.fetch = async (input, init) => {
			if (!urlOf(input).startsWith(this.host)) return new Response('ok');
			const zipped = new Blob([init!.body as Uint8Array<ArrayBuffer>]).stream();
			const chunk = new Response(zipped.pipeThrough(new DecompressionStream('gzip')))
				.json()
				.then((json) => json as Chunk);
			const answer = await this.answer();
			this.sent.push({ via: 'fetch', keepalive: init!.keepalive === true, chunk });
			return answer;
		};
	}

	record(options: ReplayOptions = {}, over: Partial<ReplayContext> = {}): ReplayHandle | null {
		const handle = replay({ sampleRate: 1, ...options }).start({
			key: 'fita_br_pub_test1234567890',
			host: this.host,
			env: 'production',
			visit: { sessionId: 's1', visitorId: 'v1', startedAt: Date.now(), isNew: true },
			personId: null,
			settings: undefined,
			warn: (message) => void this.warnings.push(message),
			...over
		});
		if (handle) this.handles.push(handle);
		return handle;
	}

	chunks(): Promise<Chunk[]> {
		return Promise.all(this.sent.map(({ chunk }) => chunk));
	}

	/** The Fita facts that went out. */
	async facts(): Promise<Record<string, unknown>[]> {
		return (await this.chunks())
			.flatMap(({ events }) => events)
			.filter(({ type, data }) => type === 5 && data.tag === 'fita')
			.map(({ data }) => data.payload!);
	}

	/** After `ms`, everything that went out, in a single text. */
	async sentAfter(ms: number): Promise<string> {
		await new Promise((resolve) => setTimeout(resolve, ms));
		for (const handle of this.handles) handle.flush();
		await vi.waitFor(() => expect(this.sent.length).toBeGreaterThan(0));
		return JSON.stringify(await this.chunks());
	}

	close(): void {
		for (const handle of this.handles) handle.stop(true);
		window.fetch = this.fetch;
		vi.restoreAllMocks();
		vi.useRealTimers();
	}
}
