// @vitest-environment happy-dom
// The Nuxt plugin for the browser (`@fita-sh/browser/nuxt`): what Vue and Nuxt caught goes once, as unhandled, with the
// page's route, and the app's answers (a 404 it threw) stay out. The whole app, built and served, is in e2e/nuxt.
import { afterEach, beforeEach, describe, expect, test } from 'vitest';

import { fitaNuxt, type NuxtApp } from '../src/nuxt.ts';
import type { Fita } from '../src/types.ts';
import { FakeFita, openPage } from './helpers.ts';

let fake: FakeFita;
let client: Fita;

/** What Nuxt gives a plugin: its hooks, which Nuxt itself calls, and the router on the page. */
function nuxt(path = '/orders/:id()') {
	const hooks: Record<string, ((error: unknown) => void)[]> = {};
	const app: NuxtApp = {
		hook: (name, fn) => (hooks[name] ??= []).push(fn),
		$router: { currentRoute: { value: { matched: [{ path: '/' }, { path }] } } }
	};
	const call = (name: string, error: unknown) => hooks[name]?.forEach((fn) => fn(error));
	return { app, hooks, call };
}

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

describe('fitaNuxt', () => {
	test("Vue's error goes once, as unhandled, with the page's route; Nuxt's wrapper of it is the same error", async () => {
		const n = nuxt();
		fitaNuxt(client, n.app);
		expect(Object.keys(n.hooks).sort()).toEqual(['app:error', 'vue:error']);
		const error = new TypeError('cannot read the order');
		n.call('vue:error', error);
		// then Nuxt's error page: showError(error) wraps it, with its message, as a 500
		n.call(
			'app:error',
			Object.assign(new Error(error.message, { cause: error }), { statusCode: 500 })
		);
		const errors = await sent();
		expect(errors).toHaveLength(1);
		expect(errors[0]!['exception'].values.at(-1)).toMatchObject({
			type: 'TypeError',
			value: 'cannot read the order',
			mechanism: { type: 'nuxt', handled: false }
		});
		expect(errors[0]!['request']).toEqual({ url: '/orders/:id' });
		const { breadcrumbs: _steps, ...rest } = errors[0]!;
		expect(JSON.stringify(rest)).not.toContain('88231');
	});

	test("the app's createError with a 3xx or 4xx is an answer; a fatal error at startup goes", async () => {
		const n = nuxt();
		fitaNuxt(client, n.app);
		n.call(
			'vue:error',
			Object.assign(new Error('Page Not Found'), { statusCode: 404, fatal: true })
		);
		n.call(
			'app:error',
			Object.assign(new Error('a plugin broke'), { statusCode: 500, unhandled: true })
		);
		expect((await sent()).map((e) => e['exception'].values.at(-1).value)).toEqual([
			'a plugin broke'
		]);
	});

	test('without a route it can read, no address goes', async () => {
		const n = nuxt();
		n.app.$router = undefined;
		fitaNuxt(client, n.app);
		n.call('vue:error', new Error('x'));
		const [error] = await sent();
		expect(error).not.toHaveProperty('request');
	});

	test('a Nuxt app without hooks, or a client that is not Fita, takes nothing and breaks nothing', async () => {
		expect(() => fitaNuxt(client, {})).not.toThrow();
		expect(() => fitaNuxt(client, null as never)).not.toThrow();
		const n = nuxt();
		fitaNuxt({} as Fita, n.app);
		expect(() => n.call('vue:error', new Error('x'))).not.toThrow();
		expect(await sent()).toEqual([]);
	});
});
