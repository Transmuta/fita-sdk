// @vitest-environment happy-dom
// The real recording, with rrweb bundled, from the field to the request: what the user types, the password and the
// card number are never sent in clear text, with any option. The test reads everything that would go out to the
// network, and not only the options rrweb gets.
import { beforeEach, describe, expect, it } from 'vitest';

import type { ReplayOptions } from '../src/index.ts';
import { openPage, Site, text } from './helpers.ts';

const SECRET = 'must-not-leak';
const CARD = '4111 1111 1111 1111';

let site: Site;
beforeEach(() => {
	openPage('https://shop.example/payment');
	site = new Site();
	return () => site.close();
});

const everyOption: [string, ReplayOptions][] = [
	['the default', {}],
	['text visible', { maskAllText: false }],
	['media visible', { blockAllMedia: false }],
	['everything visible', { maskAllText: false, blockAllMedia: false }]
];

// every type that can hold a value, and one the browser does not know
const TYPES =
	'text password hidden email tel number search url date checkbox radio file color range unknown'.split(
		' '
	);
/** What is left of `needle` in `sent`, with the rest of each one's text. */
const leaks = (sent: string, needle: string) => [
	...new Set([...sent.matchAll(new RegExp(`${needle}[\\w-]*`, 'g'))].map((m) => m[0]))
];

describe.each(everyOption)('with %s', (_name, options) => {
	it('the value of a field is not sent: not in the snapshot, while typing, in the attribute or in an added field', async () => {
		const fields = TYPES.map(
			(type) => `<input type="${type}" id="i-${type}" value="${SECRET}-${type}">`
		).join('');
		document.body.innerHTML = `<form>${fields}
			<div data-fita-unmask><input type="password" id="loose" value="${SECRET}-loose"></div>
			<label>Notes <textarea id="notes">${SECRET}-notes</textarea></label>
		</form>`;
		site.record(options);
		for (const el of document.querySelectorAll<HTMLInputElement>('input,textarea')) {
			if (el.type !== 'file') el.value = `${SECRET}-typed-${el.id}`;
			el.dispatchEvent(new Event('input', { bubbles: true }));
			el.dispatchEvent(new Event('change', { bubbles: true }));
			el.setAttribute('value', `${SECRET}-attribute-${el.id}`);
		}
		// a password the user asks to see becomes a text field
		document.querySelector('#i-password')!.setAttribute('type', 'text');
		document.querySelector('#notes')!.textContent = `${SECRET}-swapped`;
		document
			.querySelector('form')!
			.insertAdjacentHTML(
				'beforeend',
				`<input type="hidden" id="added" value="${SECRET}-added"><textarea>${SECRET}-added</textarea>`
			);
		const sent = await site.sentAfter(900);
		// what was typed shows up as a fact, only with its length
		expect(sent).toContain('"kind":"input"');
		for (const id of ['i-hidden', 'i-password', 'notes', 'added'])
			expect(sent).toContain(`"${id}"`);
		expect(leaks(sent, SECRET)).toEqual([]);
	});

	it("credentials and documents are not sent in the page's text, attributes or links", async () => {
		document.body.innerHTML = `
			<meta name="csrf-token" content="${SECRET}-meta">
			<!-- ${SECRET}-comment -->
			<a id="a" data-token="${SECRET}-attribute" href="/x?token=${SECRET}-link&page=2" title="cpf 529.982.247-25">a</a>
			<form action="/y?password=${SECRET}-action"></form>
			<div data-fita-unmask><p>card ${CARD}</p></div>
			<p id="p">card ${CARD}</p>`;
		site.record(options);
		document.querySelector('#p')!.firstChild!.nodeValue = `Bearer ${SECRET}-123`;
		document.querySelector('#a')!.setAttribute('data-token', `${SECRET}-after`);
		document.body.append(`another card: ${CARD}`);
		const sent = await site.sentAfter(50);
		expect(leaks(sent, SECRET)).toEqual([]);
		// the whole number: a piece of it shows up, by chance, in the time of an event
		expect(leaks(sent, '4111 1111')).toEqual([]);
		expect(leaks(sent, '529\\.982')).toEqual([]);
		expect(sent).toContain('page=2');
		expect(text(sent)).toContain('card [redacted]');
	});
});

describe("the page's text", () => {
	const PAGE = `
		<style>p { width: 4111111111111111px }</style>
		<p>Hey, Maria</p>
		<div data-fita-unmask><p title="Maria free">Free shipping</p></div>
		<input placeholder="Name of Maria"><input type="submit" value="Sign in as Maria">
		<div data-fita-unmask><input type="button" value="Buy Maria"></div>
		<a aria-label="Profile of Maria" href="/p">x</a>`;

	it('becomes asterisks by default, also where it is an attribute, except in what the site released', async () => {
		document.body.innerHTML = PAGE;
		site.record({});
		document.querySelector('a')!.setAttribute('aria-label', 'Account of Maria');
		const sent = text(await site.sentAfter(50));
		expect(leaks(sent, 'Maria').length).toBe(1);
		expect(sent.match(/[\w ]+ Maria|Maria [\w ]+/g)).toEqual(['Maria free', 'Buy Maria']);
		expect(sent).toContain('Free shipping');
		expect(sent).toContain('****, *****'.replace(', ', ' '));
	});

	it("when visible, it is sent as it is, and so is the page's layout", async () => {
		document.body.innerHTML = PAGE;
		site.record({ maskAllText: false });
		const sent = text(await site.sentAfter(50));
		for (const shown of ['Hey, Maria', 'Name of Maria', 'Sign in as Maria', 'Profile of Maria'])
			expect(sent).toContain(shown);
		expect(sent).toContain('4111111111111111px');
	});

	it('what is in data-fita-block is not sent, not even with everything visible', async () => {
		document.body.innerHTML = `<div data-fita-block title="${SECRET}"><p>${SECRET}</p></div>`;
		site.record({ maskAllText: false, blockAllMedia: false });
		document.querySelector('p')!.textContent = `${SECRET}-after`;
		document.querySelector('p')!.click();
		expect(leaks(await site.sentAfter(50), SECRET)).toEqual([]);
	});
});

describe('an object the site turned into text', () => {
	const json = JSON.stringify({ password: SECRET, insurance: SECRET, order: 7 });
	const attribute = json.replaceAll('"', '&quot;');

	it('is sent without the password in the text, the attribute, the label, the console, the error and the URL', async () => {
		openPage(`https://shop.example/p?q=${encodeURIComponent('x')}&token=${SECRET}`);
		document.title = json;
		document.body.innerHTML = `<button aria-label="${attribute}">b</button><p>${json}</p>
			<div data-props="${attribute}" onclick="show(${attribute})"><meta name="app-data" content="${attribute}"></div>
			<input id="i" placeholder="${attribute}">`;
		const handle = site.record(
			{ maskAllText: false },
			{ redact: { fields: ['insurance'], patterns: false } }
		)!;
		document.querySelector('button')!.click();
		document.querySelector('#i')!.dispatchEvent(new Event('input', { bubbles: true }));
		document.querySelector('div')!.setAttribute('data-props', json);
		console.warn('login', json);
		handle.error(json);
		window.dispatchEvent(new ErrorEvent('error', { message: json }));
		await window.fetch(`/api?body=${encodeURIComponent(json)}`);
		const sent = await site.sentAfter(900);
		expect(leaks(sent, SECRET)).toEqual([]);
		const kinds = (await site.facts()).map((f) => f['kind']);
		expect(kinds).toEqual(
			expect.arrayContaining(['nav', 'click', 'input', 'console', 'error', 'api'])
		);
		expect(text(sent)).toContain('data-props');
	});

	it("the site's redact option applies: the extra field disappears, the released one and the document stay", async () => {
		const page = `<p data-insurance="${SECRET}-a">{"insurance":"${SECRET}-b","cpf":"c-1"} 529.982.247-25</p>`;
		document.body.innerHTML = page;
		site.record(
			{ maskAllText: false },
			{ redact: { fields: ['insurance'], allow: ['cpf'], patterns: false } }
		);
		const sent = text(await site.sentAfter(50));
		expect(leaks(sent, SECRET)).toEqual([]);
		expect(sent).toContain('"cpf":"c-1"} 529.982.247-25');
	});

	it('without the option, the default redaction applies', async () => {
		document.body.innerHTML = `<p data-insurance="plan">{"cpf":"c-1"} 529.982.247-25</p>`;
		site.record({ maskAllText: false });
		const sent = text(await site.sentAfter(50));
		expect(sent).toContain('"data-insurance":"plan"');
		expect(sent).toContain('"cpf":"[redacted]"} [redacted]');
	});

	it("an attribute of the page's layout stays as it is", async () => {
		const style = 'width:10px;--token:#fff';
		document.body.innerHTML = `<p class="token:hover" style="${style}">a</p>`;
		site.record({ maskAllText: false });
		const sent = text(await site.sentAfter(50));
		expect(sent).toContain('token:hover');
		expect(sent).toContain('--token');
	});

	it("even when the site's extra field is inside its name: `id` is in `width`", async () => {
		document.body.innerHTML = `<table id="orders" width="613"><tbody><tr><td data-id="${SECRET}">a</td></tr></tbody></table>`;
		site.record({ maskAllText: false }, { redact: ['id'] });
		const sent = text(await site.sentAfter(50));
		expect(sent).toContain('"width":"613"');
		expect(leaks(sent, SECRET)).toEqual([]);
	});
});
