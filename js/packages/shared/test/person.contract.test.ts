// Who the user is (contract/person.json) and the device in a User-Agent (contract/devices.json).
import { readFileSync } from 'node:fs';
import { describe, expect, test, vi } from 'vitest';

import { deviceOf } from '../src/device.ts';
import {
	contextOf,
	keepNames,
	keptTraits,
	mergeTraits,
	personId,
	readTraits
} from '../src/person.ts';

const read = (name: string) =>
	JSON.parse(readFileSync(new URL(`../../../../contract/${name}.json`, import.meta.url), 'utf8'));
const person = read('person') as {
	contexts: {
		name: string;
		id: string | null;
		traits: object;
		request_device?: string;
		expected: object;
	}[];
	ids: { name: string; id: unknown; expected: string | null }[];
	kept: { name: string; traits: object; keep_properties: string[]; expected: object }[];
};
const devices = read('devices') as { cases: { user_agent: string; expected: string | null }[] };

describe('the person contract', () => {
	test.each(person.contexts)('decides with: $name', (c) => {
		const user = c.id === null ? undefined : { ...readTraits(c.traits), id: c.id };
		expect(contextOf(user, c.request_device)).toEqual(c.expected);
	});

	test.each(person.ids)('the id: $name', ({ id, expected }) => {
		expect(personId(id) || null).toBe(expected);
	});

	test.each(person.kept)('keeps: $name', (c) => {
		const sent = JSON.parse(JSON.stringify(keptTraits(readTraits(c.traits), c.keep_properties)));
		expect(sent).toEqual(c.expected);
	});

	test.each(devices.cases)('$expected: $user_agent', ({ user_agent, expected }) => {
		expect(deviceOf(user_agent) ?? null).toBe(expected);
	});
});

describe('what the app gives', () => {
	test('an id that is not one is nobody; an object that has a text (an ObjectId) is its text', () => {
		const dead = {
			toString: () => {
				throw new Error('no');
			}
		};
		for (const id of [undefined, NaN, {}, dead, Object.create(null)]) expect(personId(id)).toBe('');
		expect(personId({ toString: () => '66f0c1' })).toBe('66f0c1');
		expect(personId(12n)).toBe('12');
	});

	test('traits and properties that throw when read lose only what throws', () => {
		const properties = {
			plan: 'pro',
			get bad(): string {
				throw new Error('getter');
			}
		};
		const traits = {
			company: 'Shop X',
			properties,
			get email(): string {
				throw new Error('getter');
			}
		};
		expect(readTraits(traits)).toEqual({ company: 'Shop X', properties: { plan: 'pro' } });
		for (const odd of [null, undefined, 7, 'x']) expect(readTraits(odd)).toEqual({});
		expect(readTraits({ properties: ['pro'] })).toEqual({});
	});

	test('identify adds to the properties the user already had', () => {
		const user = readTraits({ company: 'Shop X', properties: { plan: 'free', seats: 1 } });
		mergeTraits(user, readTraits({ properties: { plan: 'pro' } }));
		expect(user).toEqual({ company: 'Shop X', properties: { plan: 'pro', seats: 1 } });
	});

	test('keepProperties takes names, and warns about anything else', () => {
		const warn = vi.fn();
		expect(keepNames([' plan ', '', 7, 'country'], warn)).toEqual(['plan', 'country']);
		expect(keepNames(undefined, warn)).toEqual([]);
		expect(warn).not.toHaveBeenCalled();
		expect(keepNames('plan', warn)).toEqual([]);
		expect(warn).toHaveBeenCalledOnce();
	});
});
