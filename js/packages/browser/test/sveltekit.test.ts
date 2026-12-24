// @vitest-environment happy-dom
// The client `handleError` of SvelteKit (`@fita-sh/browser/sveltekit`): the error SvelteKit caught while navigating
// goes once, as unhandled, with the route id in place of the page's address, and the app's hook still answers.
import { afterEach, beforeEach, describe, expect, test, vi } from 'vitest';

import { fitaHandleError } from '../src/sveltekit.ts';
import type { Fita } from '../src/types.ts';
import { FakeFita, openPage, settled } from './helpers.ts';

let fake: FakeFita;
let client: Fita;

const event = (id: string | null = '/reset/[token]') => ({
	route: { id },
	params: { token: 'secret-reset-token' },
	url: new URL('https://shop.example/reset/secret-reset-token?x=1')
});

beforeEach(() => {
	openPage('https://shop.example/reset/secret-reset-token');
	fake = new FakeFita();
	client = fake.start();
});
afterEach(async () => {
	await client.close(100);
	vi.restoreAllMocks();
});

const sent = async () => {
	await client.flush(1000);
	return fake.errors();
};

describe('fitaHandleError in the browser', () => {
	test("the unknown error goes once, as unhandled, with the route id and not the page's address", async () => {
		const handle = fitaHandleError(client, () => ({ message: 'Something broke' }));
		const error = new TypeError('load crashed');
		expect(await handle({ kind: 'unknown', error, event: event() })).toEqual({
			message: 'Something broke'
		});
		await handle({ kind: 'unknown', error, event: event() });
		const errors = await sent();
		expect(errors).toHaveLength(1);
		expect(errors[0]!['exception'].values.at(-1)).toMatchObject({
			type: 'TypeError',
			value: 'load crashed',
			mechanism: { type: 'sveltekit', handled: false }
		});
		expect(errors[0]!['request']).toEqual({ url: '/reset/[token]' });
		// the page view and the steps before the error keep the page's address, as for any error on the page (the
		// breadcrumbs hide a segment that looks like a secret); the error itself doesn't
		const { breadcrumbs, ...rest } = errors[0]!;
		expect(breadcrumbs).toBeDefined();
		expect(JSON.stringify(rest)).not.toContain('secret-reset-token');
	});

	test('without a route, no address goes', async () => {
		await fitaHandleError(client)({ kind: 'unknown', error: new Error('x'), event: event(null) });
		const [error] = await sent();
		expect(error).not.toHaveProperty('request');
	});

	test("the app's error(), SvelteKit's 404 and SvelteKit 2's 4xx are answers: nothing goes", async () => {
		const handle = fitaHandleError(client, () => undefined);
		await handle({ kind: 'app', error: { message: 'Not yours' }, event: event() });
		await handle({
			kind: 'framework',
			error: { status: 404, message: 'Not Found' },
			event: event()
		});
		await handle({ error: new Error('Not found: /x'), status: 404, event: event() });
		await handle({ error: new Error('SvelteKit 2 failure'), status: 500, event: event() });
		expect((await sent()).map((e) => e['exception'].values.at(-1).value)).toEqual([
			'SvelteKit 2 failure'
		]);
	});

	test("without the app's hook, it writes the unknown error to the console as SvelteKit's own would", async () => {
		const printed = vi.spyOn(console, 'error').mockImplementation(() => {});
		const handle = fitaHandleError(client);
		const error = new Error('x');
		expect(await handle({ kind: 'unknown', error, event: event() })).toBeUndefined();
		await handle({
			kind: 'framework',
			error: { status: 404, message: 'Not Found' },
			event: event()
		});
		expect(printed.mock.calls).toEqual([[error]]);
	});

	test("the app's hook runs even when reading the input breaks, and its own error goes up", async () => {
		const input = Object.defineProperty({ kind: 'unknown', error: new Error('x') }, 'event', {
			get() {
				throw new Error('unreadable');
			}
		});
		const mine = vi.fn(() => ({ message: 'mine' }));
		expect(await fitaHandleError(client, mine)(input as never)).toEqual({ message: 'mine' });
		expect(mine).toHaveBeenCalledOnce();
		const failing = fitaHandleError(client, () => {
			throw new Error('the app broke');
		});
		await expect(
			failing({ kind: 'unknown', error: new Error('y'), event: event() })
		).rejects.toThrow('the app broke');
	});

	test('off in Fita, the unhandled errors stay out, as the one that escapes', async () => {
		await client.close(100);
		fake = new FakeFita();
		fake.settings = { errors: { enabled: false } };
		client = fake.start();
		await settled();
		await fitaHandleError(client)({ kind: 'unknown', error: new Error('x'), event: event() });
		expect(await sent()).toEqual([]);
	});

	test('a client that is not Fita, or one that is off, takes nothing and breaks nothing', async () => {
		const mine = vi.fn(() => ({ message: 'mine' }));
		const input = { kind: 'unknown' as const, error: new Error('x'), event: event() };
		expect(await fitaHandleError({} as Fita, mine)(input)).toEqual({ message: 'mine' });
		await client.close(100);
		expect(await fitaHandleError(client, mine)(input)).toEqual({ message: 'mine' });
		expect(fake.errors()).toEqual([]);
	});
});
