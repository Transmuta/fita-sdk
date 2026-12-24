// @vitest-environment happy-dom
// Next's error boundaries (`@fita-sh/browser/next`): the error React caught in the browser goes once, as unhandled;
// the one that broke on the server (with a `digest`) stays out, since the server sent it. The whole app, built and
// served by Next, is in e2e/next.
import { afterEach, beforeEach, describe, expect, test } from 'vitest';

import { captureBoundaryError } from '../src/next.ts';
import type { Fita } from '../src/types.ts';
import { FakeFita, openPage } from './helpers.ts';

let fake: FakeFita;
let client: Fita;

beforeEach(() => {
	openPage('https://shop.example/orders/88231');
	fake = new FakeFita();
	client = fake.start();
});
afterEach(async () => {
	await client.close(100);
});

const sent = async () => {
	await client.flush(1000);
	return fake.errors();
};

describe('captureBoundaryError', () => {
	test("the browser's error goes once, as unhandled, with the route the boundary gives", async () => {
		const error = new TypeError('cannot read the order');
		captureBoundaryError(client, error, { route: '/orders/[id]' });
		// React may render the boundary again, and its effect runs again with the same error
		captureBoundaryError(client, error, { route: '/orders/[id]' });
		const errors = await sent();
		expect(errors).toHaveLength(1);
		expect(errors[0]!['exception'].values.at(-1)).toMatchObject({
			type: 'TypeError',
			value: 'cannot read the order',
			mechanism: { type: 'nextjs', handled: false }
		});
		expect(errors[0]!['request']).toEqual({ url: '/orders/[id]' });
	});

	test('without a route, no address goes', async () => {
		captureBoundaryError(client, new Error('x'));
		const [error] = await sent();
		expect(error).not.toHaveProperty('request');
	});

	test('the copy of a server error (with a digest) stays out: the server sent it', async () => {
		captureBoundaryError(
			client,
			Object.assign(new Error('An error occurred in the Server Components render.'), {
				digest: '2338173582'
			})
		);
		captureBoundaryError(client, Object.assign(new Error('a client error'), { digest: '' }));
		expect((await sent()).map((e) => e['exception'].values.at(-1).value)).toEqual([
			'a client error'
		]);
	});

	test('a client that is not Fita, or an error that throws when read, breaks nothing', async () => {
		expect(() => captureBoundaryError({} as Fita, new Error('x'))).not.toThrow();
		const hostile = new Proxy(
			{},
			{
				get() {
					throw new Error('unreadable');
				}
			}
		);
		expect(() => captureBoundaryError(client, hostile)).not.toThrow();
		expect(() => captureBoundaryError(client, new Error('y'), null as never)).not.toThrow();
		expect((await sent()).map((e) => e['exception'].values.at(-1).value)).toEqual(['y']);
	});
});
