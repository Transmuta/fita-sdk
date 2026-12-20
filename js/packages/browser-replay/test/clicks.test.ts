// @vitest-environment happy-dom
import { describe, expect, it } from 'vitest';
import { makePolicy } from '../../shared/src/redact.ts';
import { describeTarget, inputLabel, RageDetector, safeUrl } from '../src/clicks.ts';

function page(html: string) {
	document.body.innerHTML = html;
}

describe('describeTarget', () => {
	it('a button carries the short selector, its text and responds to the click', () => {
		page('<main><div class="card"><button id="buy"><span>Buy now</span></button></div></main>');
		const span = document.querySelector('span')!;
		expect(describeTarget(span)).toMatchObject({
			sel: 'button#buy',
			label: 'Buy now',
			live: true
		});
	});

	it('the text of a link, and not that of a field: the typed value is never sent', () => {
		page('<a href="/x" class="menu main">See offers</a><input id="cpf" value="123.456.789-09">');
		expect(describeTarget(document.querySelector('a')!)).toMatchObject({
			sel: 'a.menu.main',
			label: 'See offers',
			live: true
		});
		const input = describeTarget(document.querySelector('input')!);
		expect(input).toMatchObject({ sel: 'input#cpf', live: true, label: '' });
		expect(JSON.stringify(input)).not.toContain('123.456');
	});

	it('a photo does not respond to the click; what is in data-fita-block carries no text', () => {
		page(
			'<section><img class="photo"></section><div data-fita-block><button>Maria da Silva</button></div>'
		);
		expect(describeTarget(document.querySelector('img')!)).toMatchObject({
			sel: 'section > img.photo',
			live: false
		});
		expect(describeTarget(document.querySelector('button')!).label).toBe('');
	});
});

describe("the target's text with the page's text hidden (the default)", () => {
	it('becomes asterisks of the same length, except inside data-fita-unmask, which goes marked', () => {
		page(
			'<button id="a">Maria Silva</button><div data-fita-unmask><button id="b">Buy</button></div>'
		);
		expect(describeTarget(document.querySelector('#a')!, true)).toMatchObject({
			label: '***** *****',
			unmasked: false
		});
		expect(describeTarget(document.querySelector('#b')!, true)).toMatchObject({
			label: 'Buy',
			unmasked: true
		});
	});

	it("the field's label too", () => {
		page('<label for="c">Your CPF</label><input id="c">');
		expect(inputLabel(document.querySelector('#c')!, true)).toBe('**** ***');
	});
});

describe('inputLabel', () => {
	it('the label does not carry what is written in the field inside it', () => {
		page('<label>Address <textarea>10 Flower Street</textarea><i>(optional)</i></label>');
		expect(inputLabel(document.querySelector('textarea')!)).toBe('Address (optional)');
		page('<div data-fita-block><label for="f">Maria</label><input id="f"></div>');
		expect(inputLabel(document.querySelector('input')!)).toBe('');
	});

	it("a field's label, from the label, the aria-label or the placeholder", () => {
		page(
			'<label for="e">Your email</label><input id="e"><input aria-label="Password" type="password"><input placeholder="ZIP">'
		);
		const [a, b, c] = Array.from(document.querySelectorAll('input'));
		expect([inputLabel(a!), inputLabel(b!), inputLabel(c!)]).toEqual([
			'Your email',
			'Password',
			'ZIP'
		]);
	});
});

describe('RageDetector', () => {
	it('three clicks within 1 s on the same spot become rage, with the total', () => {
		const rage = new RageDetector();
		expect(rage.add(10, 10, 0)).toBe('click');
		expect(rage.add(12, 11, 200)).toBe('click');
		expect(rage.add(11, 12, 400)).toBe('rage_start');
		expect(rage.add(11, 12, 600)).toBe('rage_more');
		expect(rage.take(1_700)).toEqual({ n: 4, x: 11, y: 12 });
		expect(rage.add(300, 300, 2_000)).toBe('click');
	});

	it('a page that changes in the middle of rage takes the rage with it', () => {
		const rage = new RageDetector();
		rage.add(10, 10, 0);
		rage.add(10, 10, 100);
		rage.add(10, 10, 200);
		expect(rage.take(500)).toBeNull();
		expect(rage.take(500, true)).toEqual({ n: 3, x: 10, y: 10 });
		expect(rage.take(5_000, true)).toBeNull();
	});

	it('scattered or slow clicks are not rage', () => {
		const rage = new RageDetector();
		expect([rage.add(0, 0, 0), rage.add(200, 0, 100), rage.add(0, 0, 1_500)]).toEqual([
			'click',
			'click',
			'click'
		]);
		expect(rage.take(5_000)).toBeNull();
	});
});

describe('safeUrl', () => {
	it("replaces the value of secret parameters and removes the site's own origin", () => {
		expect(
			safeUrl(
				'https://shop.test/api/x?token=abc&page=2&password=1',
				'https://shop.test',
				makePolicy()
			)
		).toBe('/api/x?token=[redacted]&page=2&password=[redacted]');
		expect(safeUrl('https://other.test/y?code=9', 'https://shop.test', makePolicy())).toBe(
			'https://other.test/y?code=[redacted]'
		);
	});

	it('what is not a URL becomes empty', () => {
		expect(safeUrl('http://[', 'https://shop.test', makePolicy())).toBe('');
	});

	it('hides what the rest of the SDK hides: a name that contains the word, a JWT and a CPF', () => {
		expect(
			safeUrl(
				'/x?refresh_token=a%26b&state=eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.abc&doc=529.982.247-25&page=2',
				'https://shop.test',
				makePolicy()
			)
		).toBe('/x?refresh_token=[redacted]&state=[redacted]&doc=[redacted]&page=2');
	});
});
