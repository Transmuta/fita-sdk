/**
 * Who the user is, as the app says it (`identify`, `withUser`), and the two things made of it (contract/person.json):
 * what decides a flag (`contextOf`) and what `identify` sends to be kept in Analytics (`keptTraits`). The properties
 * only decide flags; the ones the app names in `keepProperties` are also kept, because a free field can hold what
 * nobody meant to store.
 */

import type { FlagContext } from './flags.ts';
import { attempt, isObject, readFields, UNREADABLE } from './safe.ts';

export type PropertyValue = string | number | boolean;
export type Device = 'mobile' | 'tablet' | 'desktop' | 'app' | 'bot' | 'other';

export type Traits = {
	email?: string | undefined;
	/** Never sent: Fita doesn't keep names. */
	name?: string | undefined;
	company?: string | undefined;
	/** What flag rules by property read (`{ plan: 'pro' }`). Not kept in Fita, except those in `keepProperties`. */
	properties?: Record<string, PropertyValue | null | undefined> | undefined;
	/** What flag rules by device read. On the server, it comes from the request's `User-Agent` without this. */
	device?: Device | undefined;
};

// what an app that isn't signed in writes by accident (`String(req.user?.id)`), and an object that has no text
const NOBODY = new Set(['', 'undefined', 'null', 'NaN', '[object Object]']);

/**
 * The user's id as text, or `''` for nobody (contract/person.json, `ids`): `withUser(req.user?.id, …)` without a
 * sign-in must not put every visitor in one user called "undefined".
 */
export function personId(id: unknown): string {
	const text = attempt(() => String(id), '');
	return NOBODY.has(text.trim()) ? '' : text;
}

const isValue = (value: unknown): value is PropertyValue =>
	typeof value === 'string' ||
	typeof value === 'boolean' ||
	(typeof value === 'number' && Number.isFinite(value));

/** The properties that are a text, a number or a boolean; the others, and what can't be read, are left out. */
function readProperties(input: unknown): Record<string, PropertyValue> | undefined {
	if (!isObject(input) || attempt(() => Array.isArray(input), true)) return undefined;
	return Object.fromEntries(
		Object.entries(readFields(input)).filter(
			(entry): entry is [string, PropertyValue] => isValue(entry[1]) && entry[1] !== UNREADABLE
		)
	);
}

/** The traits the app gave, without what can't be read (`[unreadable]` would become the user's email in Fita). */
export function readTraits(traits: unknown): Traits {
	if (!isObject(traits)) return {};
	const known = Object.fromEntries(
		Object.entries(readFields(traits)).filter(([, value]) => value !== UNREADABLE)
	) as Traits;
	if ('properties' in known) {
		const properties = readProperties(known.properties);
		if (properties) known.properties = properties;
		else delete known.properties;
	}
	return known;
}

/** Adds what `identify` said to who the user already was: the new properties join the ones of `withUser`. */
export function mergeTraits(user: Traits, known: Traits): void {
	const properties = { ...user.properties, ...known.properties };
	Object.assign(user, known);
	if (Object.keys(properties).length) user.properties = properties;
}

/** What a flag is decided with. `device` is the request's, for when the app didn't say one. */
export function contextOf(
	user: ({ id: string } & Traits) | undefined,
	device?: string
): FlagContext {
	const on = user?.device ?? device;
	return {
		...(user ? { id: user.id } : {}),
		...(user?.email ? { email: user.email } : {}),
		...(user?.company ? { company: user.company } : {}),
		...(user?.properties && Object.keys(user.properties).length
			? { properties: user.properties }
			: {}),
		...(on ? { device: on } : {})
	};
}

/** The `traits` of the `identify` event: the properties, only those the app chose to keep. */
export function keptTraits(traits: Traits, keep: readonly string[]): Record<string, unknown> {
	const properties = Object.entries(traits.properties ?? {}).filter(([name]) =>
		keep.includes(name)
	);
	return {
		email: traits.email,
		company: traits.company,
		...(properties.length ? { properties: Object.fromEntries(properties) } : {})
	};
}

/** The `keepProperties` option: a list of names. */
export function keepNames(value: unknown, warn: (message: string) => void): string[] {
	if (value === undefined || value === null) return [];
	if (!Array.isArray(value)) {
		warn('keepProperties must be a list of property names: none is kept.');
		return [];
	}
	return value
		.filter((name): name is string => typeof name === 'string')
		.map((name) => name.trim())
		.filter(Boolean);
}

/** What decides this user's flags, as text, to know whether it changed. */
export const decisive = (user: ({ id: string } & Traits) | null | undefined): string =>
	attempt(() => (user ? JSON.stringify(contextOf(user)) : ''), '');
