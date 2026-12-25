import { describe, expect, test } from 'vitest';

import { envelope, eventId, exceptionValues, parseStack } from '../src/errors.ts';
import { makePolicy } from '../src/redact.ts';

describe('the error in the Sentry format', () => {
	test('the V8 stack becomes frames from oldest to newest', () => {
		const stack = [
			'TypeError: x is undefined',
			'    at charge (/app/src/billing.js:10:5)',
			'    at async Router.handle (/app/node_modules/express/lib/router.js:20:3)',
			'    at node:internal/process/task_queues:95:5',
			'    at /app/src/index.js:3:1'
		].join('\n');
		const frames = parseStack(stack);
		expect(frames.map((f) => f.filename)).toEqual([
			'/app/src/index.js',
			'node:internal/process/task_queues',
			'/app/node_modules/express/lib/router.js',
			'/app/src/billing.js'
		]);
		expect(frames.at(-1)).toMatchObject({ function: 'charge', lineno: 10, colno: 5, in_app: true });
		expect(frames[1]!.in_app).toBe(false);
		expect(frames[2]).toMatchObject({ function: 'Router.handle', in_app: false });
	});

	test("Nitro's runtime, which the build bundles with h3 and ofetch, is not the app's code; its routes are", () => {
		// the same throw, called once by the page and once more by ofetch's retry: only the app's lines decide the issue
		const stack = [
			'Error: stock corrupted',
			'    at Object.handler (/srv/.output/server/chunks/routes/api/products/_id_.get.mjs:20:24)',
			'    at Object.handler (/srv/.output/server/chunks/nitro/nitro.mjs:1905:24)',
			'    at toNodeHandle (/srv/.output/server/chunks/nitro/nitro.mjs:2257:7)',
			'    at h3 (/srv/.output/server/node_modules/h3/dist/index.mjs:1:1)'
		].join('\n');
		expect(
			parseStack(stack).map((f) => [f.filename.replace('/srv/.output/server/', ''), f.in_app])
		).toEqual([
			['node_modules/h3/dist/index.mjs', false],
			['chunks/nitro/nitro.mjs', false],
			['chunks/nitro/nitro.mjs', false],
			['chunks/routes/api/products/_id_.get.mjs', true]
		]);
	});

	// the stack starts with the message, and the message carries what came from outside (the address, the body)
	test.each([
		['spaces', ' '.repeat(100_000) + 'x'],
		['a function name, repeated', ` at ${'a ('.repeat(30_000)}`],
		['the name and the line, repeated', ` at ${'a (b:1'.repeat(15_000)}`],
		['the line and the column, repeated', ` at ${':1:1'.repeat(25_000)}x`],
		['digits', ` at a:${'1'.repeat(100_000)}x`],
		['the at sign, repeated', 'a@http://b:1'.repeat(8_000)]
	])('a long message does not stall reading the stack: %s', (_name, message) => {
		let best = Infinity;
		for (let i = 0; i < 2; i++) {
			const started = performance.now();
			const frames = parseStack(`Error: hi\n${message}\n    at charge (/app/a.js:10:5)`);
			best = Math.min(best, performance.now() - started);
			expect(frames.at(-1)).toMatchObject({ filename: '/app/a.js', function: 'charge' });
		}
		expect(best).toBeLessThan(200);
	});

	test('the Firefox and Safari stack becomes frames too', () => {
		const stack = [
			'charge@https://shop.example/assets/app.js:10:5',
			'@https://shop.example/assets/app.js:3:1',
			'dispatch@https://shop.example/node_modules/lib/index.js:20:3'
		].join('\n');
		const frames = parseStack(stack);
		expect(frames.map((f) => [f.function, f.lineno, f.in_app])).toEqual([
			['dispatch', 20, false],
			[undefined, 3, true],
			['charge', 10, true]
		]);
	});

	test('the cause chain goes from the cause to the error the app saw, which comes last', () => {
		const root = new Error('database down');
		const error = new Error('charge failed', { cause: root });
		const values = exceptionValues(error);
		expect(values.map((v) => v.value)).toEqual(['database down', 'charge failed']);
	});

	test('what is not an Error becomes a message, and a cause cycle does not hang', () => {
		expect(exceptionValues('broke')).toEqual([{ type: 'Error', value: 'broke' }]);
		const a = new Error('a') as Error & { cause?: unknown };
		a.cause = a;
		expect(exceptionValues(a)).toHaveLength(1);
	});

	describe('an app error that throws when read still goes out, only without what cannot be read', () => {
		const boom = (): never => {
			throw new Error('unreadable');
		};
		const broken = (name: string) =>
			Object.defineProperty(new Error('gateway down'), name, { get: boom });

		test('broken message, stack, name and cause', () => {
			expect(exceptionValues(broken('message'))[0]).toMatchObject({ value: '[unreadable]' });
			expect(exceptionValues(broken('stack'))).toEqual([{ type: 'Error', value: 'gateway down' }]);
			expect(exceptionValues(broken('name'))[0]).toMatchObject({
				type: 'Error',
				value: 'gateway down'
			});
			expect(exceptionValues(broken('cause')).map((v) => v.value)).toEqual(['gateway down']);
		});

		test('what is not an error and becomes neither JSON nor text', () => {
			expect(exceptionValues({ toJSON: boom, toString: boom })).toEqual([
				{ type: 'Error', value: '[unreadable]' }
			]);
			const { proxy, revoke } = Proxy.revocable({}, {});
			revoke();
			expect(exceptionValues(proxy)).toEqual([{ type: 'Error', value: '[unreadable]' }]);
			expect(exceptionValues(10n)).toEqual([{ type: 'Error', value: '10' }]);
		});
	});

	test('with the policy, the password of an object thrown in place of an error does not go in the text', () => {
		const thrown = { code: 7, account: { password: 'secret', plan: 'pro' } };
		expect(exceptionValues(thrown, makePolicy())[0]!.value).toBe(
			'{"code":7,"account":{"password":"[redacted]","plan":"pro"}}'
		);
		// with nothing to hide, the text is the JSON's, with or without the policy
		for (const policy of [undefined, makePolicy()])
			expect(exceptionValues({ code: 7, when: new Date(0) }, policy)[0]!.value).toBe(
				'{"code":7,"when":"1970-01-01T00:00:00.000Z"}'
			);
	});

	test('the envelope gives the size of the event in bytes, even with non-ASCII text', () => {
		const id = eventId();
		expect(id).toMatch(/^[0-9a-f]{32}$/);
		const text = envelope({ event_id: id, message: 'naïve' }, { name: 't', version: '0' });
		const [header, item, body] = text.split('\n');
		expect(JSON.parse(header!).event_id).toBe(id);
		expect(JSON.parse(item!)).toEqual({ type: 'event', length: Buffer.byteLength(body!) });
	});
});
