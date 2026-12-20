// The parts of the client, by what they promise when something around them fails: the console, the queues, the
// tracing package, and what the SDK finds out from the environment.
import { afterEach, beforeEach, describe, expect, test, vi } from 'vitest';

import { registry, TRACING, type TracingBridge } from '../../shared/src/tracing-link.ts';
import { traced, untraced } from '../src/bridge.ts';
import { createClient } from '../src/client.ts';
import { discoverRelease, discoverService, isServerless } from '../src/discover.ts';
import { createGuard } from '../src/guard.ts';
import { internalOf } from '../src/internal.ts';
import { fakeIngest } from './server.ts';

afterEach(() => {
	delete registry[TRACING];
	vi.unstubAllEnvs();
	vi.useRealTimers();
	vi.restoreAllMocks();
});

describe('the console warning', () => {
	const guarded = () => {
		const lines: string[] = [];
		const guard = createGuard({
			warn: (...args: unknown[]) => lines.push(args.join(' '))
		} as unknown as Console);
		return { guard, lines };
	};

	test('goes out once a minute for each topic', () => {
		vi.useFakeTimers();
		const { guard, lines } = guarded();
		for (let i = 0; i < 3; i++) guard.warn('a', 'one');
		guard.warn('b', 'two');
		expect(lines).toEqual(['[fita] one', '[fita] two']);
		vi.advanceTimersByTime(61_000);
		guard.warn('a', 'one');
		expect(lines).toHaveLength(3);
	});

	test('a rejection gives the reason for each status', () => {
		const { guard, lines } = guarded();
		const refused = guard.refused('logs');
		refused(401, 'invalid_key');
		refused(403, 'product_not_in_plan');
		refused(400, 'invalid_json');
		expect(lines[0]).toContain('check FITA_KEY');
		expect(lines[1]).toContain(
			'rejected (product_not_in_plan): the plan does not include the product'
		);
		expect(lines[2]).toContain('rejected (400 invalid_json)');
	});

	test('an SDK call from inside another does not run: it would become a loop', () => {
		const { guard } = guarded();
		expect(guard.run('a', 'outside', () => guard.run('b', 'did not run', () => 'ran'))).toBe(
			'did not run'
		);
		expect(guard.run('a', 'outside', () => 'ran')).toBe('ran');
	});
});

describe('a broken tracing package', () => {
	const broken = (o: Partial<TracingBridge>) => {
		registry[TRACING] = {
			current: () => undefined,
			onFlag() {},
			onUser() {},
			onError() {},
			suppress: (fn) => fn(),
			...o
		};
	};

	test('its error becomes undefined, and without it nothing runs', () => {
		const call = vi.fn();
		expect(traced(call)).toBeUndefined();
		expect(call).not.toHaveBeenCalled();
		broken({
			current: () => {
				throw new Error('defect');
			}
		});
		expect(traced((t) => t.current())).toBeUndefined();
	});

	test('if it breaks before the send, the send goes out anyway; after it, it does not go out twice', () => {
		const send = vi.fn(() => 'sent');
		broken({
			suppress: () => {
				throw new Error('defect');
			}
		});
		expect(untraced(send)).toBe('sent');
		broken({
			suppress: (fn) => {
				fn();
				throw new Error('defect');
			}
		});
		send.mockClear();
		expect(() => untraced(send)).toThrow('defect');
		expect(send).toHaveBeenCalledTimes(1);
	});

	test('the log reaches Fita with its suppress broken', async () => {
		broken({
			suppress: () => {
				throw new Error('defect');
			}
		});
		const ingest = await fakeIngest();
		const client = createClient();
		client.init({
			key: 'fita_br_sec_test1234567890',
			host: ingest.url,
			console: false,
			flushOnExit: false,
			captureUncaught: false
		});
		client.info('charging');
		expect(await client.close(2000)).toBe(true);
		expect((await ingest.waitFor('/v1/logs'))[0]!.body).toContain('charging');
		await ingest.close();
	});
});

test('a full queue drops and warns, and the app does not wait', async () => {
	const lines: string[] = [];
	const ingest = await fakeIngest();
	ingest.status['/v1/logs'] = 503;
	const client = createClient({
		console: { warn: (...args: unknown[]) => lines.push(args.join(' ')) } as unknown as Console
	});
	client.init({
		key: 'fita_br_sec_test1234567890',
		host: ingest.url,
		console: false,
		flushOnExit: false,
		captureUncaught: false,
		bufferBytes: 2000
	});
	for (let i = 0; i < 50; i++) client.info(`line ${i}`);
	expect(lines.join()).toMatch(/the logs queue is full \(is Fita not responding\?\): \d+ items/);
	expect(await client.close(200)).toBe(false);
	await ingest.close();
});

describe('what is found out from the environment', () => {
	beforeEach(() => {
		for (const name of ['OTEL_SERVICE_NAME', 'npm_package_name', 'GITHUB_SHA', 'SOURCE_VERSION'])
			vi.stubEnv(name, undefined);
	});

	test('the service: OTEL_SERVICE_NAME, npm, and the package.json of the script or of the directory', () => {
		// the script is vitest's, which lives in node_modules and isn't the app's: the current directory's is used
		expect(discoverService()).toBe('fita-sdk-js');
		vi.stubEnv('npm_package_name', 'from-npm');
		expect(discoverService()).toBe('from-npm');
		vi.stubEnv('OTEL_SERVICE_NAME', ' from-otel ');
		expect(discoverService()).toBe('from-otel');
	});

	test('with no package.json at all, the service is node', () => {
		vi.spyOn(process, 'cwd').mockReturnValue('/');
		expect(discoverService()).toBe('node');
	});

	test("the release: the deploy platform's commit; empty does not count", () => {
		expect(discoverRelease()).toBeUndefined();
		vi.stubEnv('SOURCE_VERSION', 'abc');
		vi.stubEnv('HEROKU_SLUG_COMMIT', '  ');
		expect(discoverRelease()).toBe('abc');
	});

	test('in a function', () => {
		expect(isServerless()).toBe(false);
		vi.stubEnv('K_SERVICE', 'checkout');
		expect(isServerless()).toBe(true);
	});
});

test('an integration with another object in place of the client finds nothing', () => {
	for (const other of [undefined, null, 'fita', {}]) expect(internalOf(other)).toBeUndefined();
	expect(internalOf(createClient())).toBeDefined();
});
