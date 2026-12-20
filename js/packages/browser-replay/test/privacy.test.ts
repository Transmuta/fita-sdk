// @vitest-environment happy-dom
import { describe, expect, it } from 'vitest';
import { maskTextFn, privacyOptions } from '../src/privacy.ts';

describe('privacyOptions', () => {
	it('the default (as in Sentry): every field, all text and all media hidden', () => {
		const options = privacyOptions({ maskText: true, blockMedia: true });
		expect(options.maskAllInputs).toBe(true);
		expect(options.maskTextSelector).toBe('*');
		expect(options.blockSelector).toContain('[data-fita-block]');
		expect(options.blockSelector).toContain('img');
		expect(options.blockSelector).toContain('video');
	});

	it('with text and media released by the tag, fields stay hidden and so does the block', () => {
		const options = privacyOptions({ maskText: false, blockMedia: false });
		expect(options.maskAllInputs).toBe(true);
		expect(options.maskTextSelector).toBeUndefined();
		expect(options.blockSelector).toBe('[data-fita-block]');
	});
});

describe('maskTextFn', () => {
	it('replaces each letter with *, keeping the spaces', () => {
		// an accented letter on purpose: it is also one asterisk
		document.body.innerHTML = '<p id="a">Olá, Maria</p>';
		expect(maskTextFn('Olá, Maria', document.querySelector('#a'))).toBe('**** *****');
	});

	it('text inside data-fita-unmask shows', () => {
		document.body.innerHTML = '<div data-fita-unmask><p id="b">Free shipping</p></div>';
		expect(maskTextFn('Free shipping', document.querySelector('#b'))).toBe('Free shipping');
	});
});
