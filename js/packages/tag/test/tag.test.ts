// @vitest-environment happy-dom
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { Fita, Options } from '../../browser/src/index.ts';
import { start } from '../src/tag.ts';

const attrs = (values: Record<string, string>) => ({
	getAttribute: (name: string) => values[name] ?? null
});

let inits: Options[];
let client: Fita;
let warn: ReturnType<typeof vi.spyOn>;

beforeEach(() => {
	inits = [];
	client = { init: (options: Options) => inits.push(options) } as unknown as Fita;
	warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
});
afterEach(() => warn.mockRestore());

describe('start', () => {
	it("turns the client on with the tag's options and replay, and puts it in window.fita", () => {
		const target: { fita?: Fita } = {};
		expect(start(attrs({ 'data-key': 'fita_br_pub_abc' }), target, client)).toBe(true);
		expect(target.fita).toBe(client);
		expect(inits).toHaveLength(1);
		expect(inits[0]).toMatchObject({ key: 'fita_br_pub_abc', consent: 'granted' });
		expect(inits[0]?.replay?.name).toBe('replay');
		expect(warn).not.toHaveBeenCalled();
	});

	it('with data-replay="off", turns on without replay', () => {
		const target: { fita?: Fita } = {};
		start(attrs({ 'data-key': 'fita_br_pub_abc', 'data-replay': 'off' }), target, client);
		expect(inits[0]).not.toHaveProperty('replay');
	});

	it('with the secret key, warns and turns nothing on', () => {
		const target: { fita?: Fita } = {};
		expect(start(attrs({ 'data-key': 'fita_br_sec_abc' }), target, client)).toBe(false);
		expect(inits).toHaveLength(0);
		expect(target.fita).toBeUndefined();
		expect(warn).toHaveBeenCalledOnce();
	});

	it('with Fita already on in the page, warns and does not turn on a second one', () => {
		const other = {} as Fita;
		const target: { fita?: Fita } = { fita: other };
		expect(start(attrs({ 'data-key': 'fita_br_pub_abc' }), target, client)).toBe(false);
		expect(target.fita).toBe(other);
		expect(inits).toHaveLength(0);
		expect(warn).toHaveBeenCalledOnce();
	});
});
