// @vitest-environment happy-dom
// The recording's lifetime, with the real rrweb: sampling, the mode that only sends after an error, the page change, the
// facts of the timeline, a request that fails and the end. None of it can reach the site.
import { record } from '@rrweb/record';
import { beforeEach, describe, expect, it, vi } from 'vitest';

import { claimRecorder, counter, decideRecording, SEQ } from '../src/visit.ts';
import { openPage, Site, urlOf, type Chunk } from './helpers.ts';

let site: Site;
beforeEach(() => {
	openPage('https://shop.example/cart');
	document.title = 'Cart';
	site = new Site();
	return () => site.close();
});

const wait = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
const kinds = (facts: Record<string, unknown>[]) => facts.map((f) => f['kind']);
const click = (el: Element, x: number, y: number) => {
	const event = new MouseEvent('click', { bubbles: true });
	Object.defineProperties(event, { pageX: { value: x }, pageY: { value: y } });
	el.dispatchEvent(event);
};

describe('which visits are recorded', () => {
	it('the choice applies to the whole visit, and the one from another visit does not', () => {
		const rates = { sampleRate: 0.5, onError: 0.5 };
		expect(decideRecording(localStorage, 'a', rates, () => 0.4)).toBe('record');
		expect(decideRecording(localStorage, 'a', rates, () => 0.9)).toBe('record');
		expect(decideRecording(localStorage, 'b', rates, () => 0.9)).toBe('off');
		const draws = [0.9, 0.1];
		expect(decideRecording(localStorage, 'c', rates, () => draws.shift()!)).toBe('on_error');
	});

	it('one not sampled, one turned off in Fita and one from another tab do not record', () => {
		expect(site.record({ sampleRate: 0, onError: 0 })).toBeNull();
		localStorage.clear();
		const settings = { enabled: false, sampleRate: 1, onError: 1 };
		expect(site.record({}, { settings })).toBeNull();
		localStorage.clear();
		claimRecorder(localStorage, 's1', 'other', Date.now());
		expect(site.record()).toBeNull();
		// the other tab closed: with no sign of it for more than 10 s, this one takes over
		claimRecorder(localStorage, 's1', 'other', Date.now() - 11_000);
		localStorage.setItem(
			'fita_replay_owner',
			JSON.stringify({ s: 's1', t: 'other', at: Date.now() - 11_000 })
		);
		expect(site.record()).not.toBeNull();
	});

	it.each([
		['sampled', { sampleRate: 1 }],
		['waiting for an error', { sampleRate: 0, onError: 1 }]
	])('the next page in the same tab continues the recording: visit %s', async (_name, rates) => {
		site.record(rates);
		window.dispatchEvent(new Event('pagehide'));
		const before = site.sent.length;
		// the browser threw away the previous page, and this one was born right after
		const next = site.record(rates)!;
		next.error('on the second page');
		next.flush();
		await vi.waitFor(() => expect(site.sent.length).toBeGreaterThan(before));
		const last = (await site.chunks()).at(-1)!;
		expect(last.view).toBe(1);
		expect(JSON.stringify(last)).toContain('on the second page');
	});

	it('where localStorage is blocked, it neither records nor throws', () => {
		const own = Object.getOwnPropertyDescriptor(window, 'localStorage')!;
		Object.defineProperty(window, 'localStorage', {
			configurable: true,
			get() {
				throw new DOMException('blocked', 'SecurityError');
			}
		});
		try {
			expect(site.record()).toBeNull();
		} finally {
			Object.defineProperty(window, 'localStorage', own);
		}
	});

	it('a visit of more than an hour stops being recorded, with what it already had', async () => {
		vi.useFakeTimers({ toFake: ['setInterval', 'clearInterval', 'Date'] });
		site.record();
		await vi.advanceTimersByTimeAsync(61 * 60_000);
		await vi.waitFor(() => expect(site.sent.length).toBeGreaterThan(0));
		const before = site.sent.length;
		console.warn('after');
		window.dispatchEvent(new Event('pagehide'));
		expect(site.sent).toHaveLength(before);
		// one that is already old when it arrives does not even start
		site.record({}, { visit: { ...visit, startedAt: Date.now() - 2 * 3600_000 } })!.flush();
		expect(site.sent).toHaveLength(before);
	});
});

const visit = { sessionId: 's1', visitorId: 'v1', startedAt: Date.now(), isNew: true };

describe('a visit that is only sent after an error', () => {
	it('nothing is sent until the error; then what came before is sent, and the rest of the visit', async () => {
		const handle = site.record({ sampleRate: 0, onError: 1 }, { personId: 'u_1' })!;
		console.warn('before the error');
		handle.flush();
		window.dispatchEvent(new Event('pagehide'));
		await wait(20);
		expect(site.sent).toEqual([]);
		window.dispatchEvent(
			new ErrorEvent('error', { message: 'broke', filename: '/a.js', lineno: 7 })
		);
		const sent = await site.sentAfter(20);
		expect(sent).toContain('before the error');
		expect((await site.facts()).find((f) => f['kind'] === 'error')).toMatchObject({
			message: 'broke',
			where: '/a.js:7'
		});
		expect((await site.chunks())[0]).toMatchObject({ person_id: 'u_1', session_id: 's1' });
		// the visit's next page already records from the start
		expect(decideRecording(localStorage, 's1', { sampleRate: 0, onError: 0 })).toBe('record');
	});

	it('keeps only the last minute: what comes before the previous snapshot leaves memory', async () => {
		const handle = site.record({ sampleRate: 0, onError: 1 })!;
		for (const text of ['first', 'second', 'third', 'fourth']) {
			console.warn(text);
			// the snapshot rrweb takes by itself every 30 s
			record.takeFullSnapshot(true);
		}
		handle.error('now');
		handle.flush();
		await vi.waitFor(() => expect(site.sent.length).toBeGreaterThan(0));
		const sent = JSON.stringify(await site.chunks());
		expect(sent).not.toContain('first');
		expect(sent).toContain('fourth');
		// it starts with the URL and the snapshot, otherwise it cannot be watched
		expect((await site.chunks())[0]!.events.slice(0, 2).map((e) => e.type)).toEqual([4, 2]);
	});
});

describe("the visit's timeline", () => {
	it('the click, rage, typing, scrolling and the page change', async () => {
		document.body.innerHTML =
			'<button id="buy">Buy</button><label>Name <input id="name"></label><input type="checkbox" id="ok">';
		const handle = site.record({ maskAllText: false })!;
		const button = document.querySelector('#buy')!;
		click(button, 10, 10);
		for (let i = 0; i < 4; i++) click(document.body, 300, 300);
		const field = document.querySelector<HTMLInputElement>('#name')!;
		field.value = 'Ana';
		field.dispatchEvent(new Event('input', { bubbles: true }));
		document.querySelector('#ok')!.dispatchEvent(new Event('input', { bubbles: true }));
		await wait(850);
		history.pushState({}, '', '/payment');
		document.title = 'Payment';
		handle.navigate();
		await site.sentAfter(20);
		const facts = await site.facts();
		expect(kinds(facts)).toEqual([
			'nav',
			'click',
			'click',
			'click',
			'input',
			'rage',
			'scroll',
			'nav'
		]);
		expect(facts[1]).toMatchObject({ sel: 'button#buy', label: 'Buy', live: true });
		expect(facts[1]).toHaveProperty('pw');
		expect(facts[4]).toMatchObject({ label: 'Name', chars: 3, unmasked: false });
		expect(facts[5]).toMatchObject({ n: 4, live: false });
		expect(facts[7]).toMatchObject({ path: '/payment', title: 'Payment' });
		// each chunk belongs to only one page
		const chunks = await site.chunks();
		expect(chunks.map((c) => [c.seq, c.view, c['path']])).toEqual([
			[0, 0, '/cart'],
			[1, 1, '/payment']
		]);
	});

	it('a page that is not recorded keeps nothing, not even its error, and the next one skips its view', async () => {
		document.body.innerHTML = '<button id="buy">Buy</button>';
		const handle = site.record({ ignorePages: ['/account/*'] })!;
		await wait(50);
		history.pushState({}, '', '/account/orders');
		document.title = 'Orders';
		handle.navigate();
		document.body.innerHTML = '<p>card ending 4242</p>';
		click(document.body, 10, 10);
		handle.error('on the account page');
		console.error('from the account page');
		await wait(50);
		history.pushState({}, '', '/payment');
		document.title = 'Payment';
		handle.navigate();
		await site.sentAfter(20);
		const chunks = await site.chunks();
		expect(chunks.map((c) => [c.view, c['path']])).toEqual([
			[0, '/cart'],
			[2, '/payment']
		]);
		const sent = JSON.stringify(chunks);
		for (const leak of ['account', '4242', 'Orders']) expect(sent).not.toContain(leak);
	});

	it('waiting for an error, an error on a page that is not recorded does not start recording', async () => {
		openPage('https://shop.example/account/orders');
		const handle = site.record({ sampleRate: 0, onError: 1, ignorePages: ['/account/*'] })!;
		handle.error('on the account page');
		handle.flush();
		await wait(50);
		expect(site.sent).toEqual([]);
		// the next page that is recorded starts again, and an error there sends it
		history.pushState({}, '', '/cart');
		handle.navigate();
		handle.error('on the cart');
		handle.flush();
		await vi.waitFor(() => expect(site.sent.length).toBeGreaterThan(0));
		const chunks = await site.chunks();
		expect(chunks.every((c) => c['path'] === '/cart')).toBe(true);
		expect(JSON.stringify(chunks)).not.toContain('on the account page');
	});

	it('only record: the list from Fita wins over the code, and never record from both sides adds up', async () => {
		const handle = site.record(
			{ pages: ['/cart'], ignorePages: ['/payment'] },
			{
				settings: {
					enabled: true,
					sampleRate: undefined,
					onError: undefined,
					pages: ['/checkout/*', '/payment'],
					ignorePages: ['/checkout/card']
				}
			}
		)!;
		for (const path of ['/checkout/address', '/checkout/card', '/payment', '/checkout/review']) {
			await wait(20);
			history.pushState({}, '', path);
			handle.navigate();
		}
		await site.sentAfter(20);
		// the cart, from the code's list, lost to Fita's; the card and the payment never record
		expect((await site.chunks()).map((c) => [c.view, c['path']])).toEqual([
			[1, '/checkout/address'],
			[4, '/checkout/review']
		]);
	});

	it("the site's request, with the URL redacted, and a failing one still fails for the site", async () => {
		const real = window.fetch;
		window.fetch = async (input, init) => {
			if (urlOf(input).includes('/down')) throw new TypeError('network down');
			return real(input, init);
		};
		vi.spyOn(XMLHttpRequest.prototype, 'send').mockImplementation(function (this: XMLHttpRequest) {
			this.dispatchEvent(new Event('loadend'));
		});
		site.record();
		const answer = await fetch('/api/shipping?token=x', { method: 'post' });
		expect(await answer.text()).toBe('ok');
		await expect(fetch('/api/down')).rejects.toThrow('network down');
		// `location` and `URL` are also addresses
		await fetch(location as unknown as string);
		await fetch(new URL('/api/url', location.href));
		const xhr = new XMLHttpRequest();
		xhr.open('PUT', '/api/xhr');
		xhr.send();
		await site.sentAfter(20);
		const calls = (await site.facts()).filter((f) => f['kind'] === 'api');
		expect(calls.map((c) => [c['method'], c['url'], c['status']])).toEqual([
			['POST', '/api/shipping?token=[redacted]', 200],
			['GET', '/api/down', 0],
			['GET', '/cart', 200],
			['GET', '/api/url', 200],
			['PUT', '/api/xhr', 0]
		]);
	});

	it('what the site writes or rejects and cannot be read does not throw in it, and the password does not go in the text', async () => {
		site.record();
		const loop = Object.create(null) as Record<string, unknown>;
		loop['self'] = loop;
		expect(() => console.warn(loop)).not.toThrow();
		expect(() =>
			console.error({ account: { password: 'must-not-leak' } }, new Error('e'))
		).not.toThrow();
		console.warn('[fita]', 'a warning from the SDK');
		const reject = (reason: unknown) =>
			window.dispatchEvent(Object.assign(new Event('unhandledrejection'), { reason }));
		expect(() =>
			[loop, { message: { password: 'must-not-leak' } }, 'text', new Error('error')].map(reject)
		).not.toThrow();
		const sent = await site.sentAfter(20);
		expect(sent).not.toContain('must-not-leak');
		const facts = (await site.facts()).slice(1);
		expect(facts.map((f) => f['text'] ?? f['message'])).toEqual([
			'[unreadable]',
			'{"account":{"password":"[redacted]"}} e',
			'[unreadable]',
			'[object Object]',
			'text',
			'error'
		]);
	});
});

it('an error inside rrweb loses only its own event, and does not show up in the site', async () => {
	document.body.innerHTML = '<p id="a">a</p>';
	site.record();
	const onError = vi.fn();
	window.addEventListener('error', onError);
	const node = vi.spyOn(record.mirror, 'getNode').mockImplementation(() => {
		throw new Error('rrweb broke');
	});
	document.querySelector('#a')!.setAttribute('class', 'lost');
	await wait(20);
	node.mockRestore();
	document.querySelector('#a')!.setAttribute('class', 'after');
	const sent = await site.sentAfter(20);
	window.removeEventListener('error', onError);
	expect(onError).not.toHaveBeenCalled();
	expect(sent).not.toContain('lost');
	expect(sent).toContain('after');
});

describe('sending', () => {
	const filler = (i: number) => ({ i, text: `${Math.sin(i)}`.repeat(4) });

	it('on a closing page it goes through sendBeacon; refused or broken, it goes through fetch with keepalive', async () => {
		site.record();
		window.dispatchEvent(new Event('pagehide'));
		expect(site.sent.map((s) => s.via)).toEqual(['beacon']);
		site.beacon = () => false;
		console.warn('refused');
		window.dispatchEvent(new Event('pagehide'));
		await vi.waitFor(() => expect(site.sent).toHaveLength(2));
		site.beacon = () => {
			throw new TypeError('blocked');
		};
		console.warn('broken');
		expect(() => window.dispatchEvent(new Event('pagehide'))).not.toThrow();
		await vi.waitFor(() => expect(site.sent).toHaveLength(3));
		expect(site.sent.slice(1).map((s) => [s.via, s.keepalive])).toEqual([
			['fetch', true],
			['fetch', true]
		]);
		expect(JSON.stringify(await site.chunks())).toMatch(/refused.*broken/);
	});

	it('a hidden tab sends right away', () => {
		site.record();
		Object.defineProperty(document, 'visibilityState', { configurable: true, value: 'hidden' });
		document.dispatchEvent(new Event('visibilitychange'));
		Reflect.deleteProperty(document, 'visibilityState');
		expect(site.sent).toHaveLength(1);
	});

	it('a keepalive the browser refuses goes without it', async () => {
		site.beacon = () => false;
		const real = window.fetch;
		window.fetch = async (input, init) => {
			if (init?.keepalive) throw new TypeError('Failed to fetch');
			return real(input, init);
		};
		site.record();
		window.dispatchEvent(new Event('pagehide'));
		await vi.waitFor(() => expect(site.sent).toHaveLength(1));
		expect(site.sent[0]!.keepalive).toBe(false);
		expect(site.warnings).toEqual([]);
	});

	it('a network that is down becomes a warning, and what comes after is still sent', async () => {
		const handle = site.record()!;
		site.beacon = () => false;
		site.answer = () => Promise.reject(new TypeError('network down'));
		handle.flush();
		await vi.waitFor(() => expect(site.warnings).toEqual(['could not send the session replay.']));
		site.answer = async () => new Response('ok');
		console.warn('after');
		handle.flush();
		await vi.waitFor(() => expect(site.sent).toHaveLength(1));
		expect(await site.facts()).toMatchObject([{ text: 'after' }]);
	});

	it('a page that is too large warns once, and the rest of the visit is sent', async () => {
		// random, so that gzip does not help
		const random = new Uint8Array(800_000).map(() => 48 + Math.random() * 74);
		document.body.innerHTML = '<p></p>';
		// in a layout attribute, which redaction does not cut
		document.querySelector('p')!.setAttribute('class', new TextDecoder().decode(random));
		site.record()!.flush();
		await vi.waitFor(() => expect(site.warnings).toHaveLength(1), { timeout: 4000 });
		expect(site.warnings[0]).toContain('too large');
		console.warn('after');
		expect(await site.sentAfter(20)).toContain('after');
		expect(site.warnings).toHaveLength(1);
	});

	it('what piles up goes out before the 5 s, in chunks with consecutive numbers', async () => {
		site.record();
		for (let i = 0; i < 600; i++) console.warn(filler(i), 'x'.repeat(480));
		await vi.waitFor(() => expect(site.sent.length).toBeGreaterThan(0));
		await site.sentAfter(50);
		const seqs = (await site.chunks()).map((c) => c.seq);
		expect(seqs).toEqual(seqs.map((_, i) => i));
	});

	it('a full localStorage does not make one chunk overwrite another', async () => {
		const own = Object.getOwnPropertyDescriptor(window, 'localStorage')!;
		const full = {
			getItem: () => null,
			setItem() {
				throw new DOMException('full', 'QuotaExceededError');
			}
		};
		Object.defineProperty(window, 'localStorage', { configurable: true, value: full });
		try {
			const handle = site.record()!;
			for (const text of ['one', 'two']) {
				console.warn(text);
				handle.navigate();
			}
			handle.stop(false);
		} finally {
			Object.defineProperty(window, 'localStorage', own);
		}
		const chunks = await site.chunks();
		expect(chunks).toHaveLength(3);
		expect(new Set(chunks.map((c: Chunk) => c.seq)).size).toBe(chunks.length);
		expect(Math.max(...chunks.map((c) => c.view))).toBe(2);
	});

	it('the chunk count continues on the next page, and starts over in another visit', () => {
		const page = counter(localStorage, SEQ, 'a');
		expect([page(), page()]).toEqual([0, 1]);
		expect(counter(localStorage, SEQ, 'a')()).toBe(2);
		expect(counter(localStorage, SEQ, 'b')()).toBe(0);
		localStorage.setItem('fita_replay_seq', '{"s":"c","n":"garbage"}');
		expect(counter(localStorage, SEQ, 'c')()).toBe(0);
	});
});

describe('the end', () => {
	it('with consent withdrawn, what was stored is not sent', async () => {
		const handle = site.record()!;
		console.warn('stored');
		handle.stop(true);
		window.dispatchEvent(new Event('pagehide'));
		await wait(1050);
		expect(site.sent).toEqual([]);
	});

	it('whoever consents again records again, without repeated facts', async () => {
		const before = { fetch: window.fetch, warn: console.warn };
		document.body.innerHTML = '<input id="name">';
		site.record()!.stop(true);
		// the page is the site's own again
		expect({ fetch: window.fetch, warn: console.warn }).toEqual(before);
		const field = document.querySelector('#name')!;
		const handle = site.record()!;
		field.dispatchEvent(new Event('input', { bubbles: true }));
		handle.stop(true);
		site.record();
		console.warn('once');
		await fetch('/api/a');
		await site.sentAfter(900);
		expect(kinds(await site.facts())).toEqual(['nav', 'console', 'api']);
	});

	it('a normal stop sends what is left, and nothing more after it', () => {
		const handle = site.record()!;
		console.warn('last');
		handle.stop(false);
		expect(site.sent).toHaveLength(1);
		handle.navigate();
		handle.error('late');
		handle.flush();
		console.warn('after');
		expect(site.sent).toHaveLength(1);
	});

	it("the SDK's own requests do not go on the timeline", async () => {
		const handle = site.record()!;
		await fetch(`${site.host}/v1/events`, { body: await gz('{"events":[]}') });
		handle.flush();
		await wait(20);
		expect(kinds(await site.facts())).toEqual(['nav']);
	});
});

async function gz(text: string): Promise<Uint8Array<ArrayBuffer>> {
	const zipped = new Blob([text]).stream().pipeThrough(new CompressionStream('gzip'));
	return new Uint8Array(await new Response(zipped).arrayBuffer());
}
