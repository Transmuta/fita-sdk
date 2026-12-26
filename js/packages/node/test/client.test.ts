import { readFileSync } from 'node:fs';
import { afterEach, beforeEach, describe, expect, test, vi } from 'vitest';

import { createClient } from '../src/client.ts';
import type { Fita, Options } from '../src/types.ts';
import { VERSION } from '../src/version.ts';
import { fakeIngest, type FakeIngest } from './server.ts';

const KEY = 'fita_br_sec_test1234567890';

let ingest: FakeIngest;
let client: Fita;
let warnings: string[];
let printed: string[];

function fakeConsole(): Console {
	const write =
		(into: string[]) =>
		(...args: unknown[]) =>
			into.push(args.map(String).join(' '));
	return {
		debug: write(printed),
		log: write(printed),
		info: write(printed),
		warn: write(warnings),
		error: write(printed)
	} as unknown as Console;
}

function start(o: Options = {}, console = fakeConsole()): Fita {
	client = createClient({ console });
	client.init({
		key: KEY,
		host: ingest.url,
		console: false,
		flushOnExit: false,
		captureUncaught: false,
		service: 'checkout',
		...o
	});
	return client;
}

const toggle = (key: string, rules: unknown[], on = true) => ({
	key,
	kind: 'toggle',
	variants: [
		{ key: 'off', value: 'false' },
		{ key: 'on', value: 'true' }
	],
	fallback: 'off',
	on,
	rules,
	rest: 'off'
});
const everyone = { who: { kind: 'everyone' }, percent: 100, split: { on: 100 } };

beforeEach(async () => {
	for (const name of Object.keys(process.env))
		if (name.startsWith('FITA_')) delete process.env[name];
	warnings = [];
	printed = [];
	ingest = await fakeIngest();
});

afterEach(async () => {
	vi.unstubAllGlobals();
	await client?.close(500);
	await ingest.close();
});

describe('logs', () => {
	test('go out in a batch, with the key in the header and never in the address', async () => {
		start();
		client.info('charging', { order: 88231 });
		client.warn('slow');
		await client.flush(2000);
		const [req] = await ingest.waitFor('/v1/logs');
		expect(req!.headers.authorization).toBe(`Bearer ${KEY}`);
		expect(req!.headers['user-agent']).toBe(`fita-sh-node/${VERSION}`);
		expect(ingest.received.every((r) => !r.path.includes(KEY))).toBe(true);
		const lines = JSON.parse(req!.body) as Record<string, unknown>[];
		expect(lines).toHaveLength(2);
		expect(lines[0]).toMatchObject({
			level: 'info',
			message: 'charging',
			order: 88231,
			service: 'checkout',
			env: 'production'
		});
	});

	test('the password and the CPF do not leave, not even if beforeSend tries to put them back', async () => {
		start({ beforeSend: (item) => ({ ...item, data: { ...item.data, token: 'abc' } }) });
		// the field names are in Portuguese on purpose: redaction knows them
		client.info('sign-up 529.982.247-25', { senha: 'must-not-leak', cartao: '4111111111111111' });
		await client.flush(2000);
		const [line] = JSON.parse((await ingest.waitFor('/v1/logs'))[0]!.body) as Record<
			string,
			unknown
		>[];
		expect(line).toMatchObject({
			message: 'sign-up [redacted]',
			senha: '[redacted]',
			cartao: '[redacted]',
			token: '[redacted]'
		});
		expect(JSON.stringify(line)).not.toContain('must-not-leak');
	});

	test("the app's redact: lets an exact name through, and warns when it is a credential's", async () => {
		start({ redact: { allow: ['discard', 'password'], patterns: false } });
		client.info('cpf 529.982.247-25', { discard: 3, password: 'x', old_password: 'y' });
		await client.flush(2000);
		const [line] = JSON.parse((await ingest.waitFor('/v1/logs'))[0]!.body) as Record<
			string,
			unknown
		>[];
		expect(line).toMatchObject({
			message: 'cpf 529.982.247-25',
			discard: 3,
			password: 'x',
			old_password: '[redacted]'
		});
		expect(warnings.join()).toContain('lets password through');
	});

	test('a count of tokens and a boolean stay in the fields and in a message written from an object', async () => {
		start();
		const usage = {
			prompt_tokens: 812,
			hasPassword: true,
			password: 1234,
			tokens: ['must-not-leak']
		};
		client.info('usage', usage);
		client.info(usage as never);
		await client.flush(2000);
		const lines = JSON.parse((await ingest.waitFor('/v1/logs'))[0]!.body) as Record<
			string,
			unknown
		>[];
		expect(lines[0]).toMatchObject({
			prompt_tokens: 812,
			hasPassword: true,
			password: '[redacted]',
			tokens: '[redacted]'
		});
		const text = JSON.stringify(lines[1]);
		expect(text).toContain('prompt_tokens: 812');
		expect(text).toContain('hasPassword: true');
		expect(text).not.toMatch(/1234|must-not-leak/);
	});

	test('below the minimum level, nothing goes out', async () => {
		start({ logLevel: 'warn' });
		client.info('stays');
		client.error('goes');
		await client.flush(2000);
		const lines = JSON.parse((await ingest.waitFor('/v1/logs'))[0]!.body) as Record<
			string,
			unknown
		>[];
		expect(lines.map((l) => l['message'])).toEqual(['goes']);
	});

	test("the app's console goes too, and the SDK's own warning does not come back to Fita", async () => {
		const console = fakeConsole();
		start({ console: true }, console);
		console.log('server up on port %d', 3000);
		console.error(new Error('failed'));
		await client.flush(2000);
		const lines = JSON.parse((await ingest.waitFor('/v1/logs'))[0]!.body) as Record<
			string,
			unknown
		>[];
		expect(lines[0]).toMatchObject({
			level: 'info',
			message: 'server up on port 3000',
			logger: 'console'
		});
		expect(lines[1]).toMatchObject({ level: 'error', logger: 'console' });
		// the original console gets the arguments as they came (the fake one just joins them)
		expect(printed[0]).toBe('server up on port %d 3000');
	});

	test('close puts the console back as it was', async () => {
		const console = fakeConsole();
		const before = console.log;
		start({ console: true }, console);
		expect(console.log).not.toBe(before);
		await client.close(500);
		expect(console.log).toBe(before);
	});
});

describe('the release', () => {
	const release = () => warnings.filter((w) => w.includes('FITA_RELEASE'));
	// the deploy platform's commit counts as the release, and the CI that runs this has one (GITHUB_SHA)
	const PLATFORM = [
		'VERCEL_GIT_COMMIT_SHA',
		'RENDER_GIT_COMMIT',
		'RAILWAY_GIT_COMMIT_SHA',
		'HEROKU_SLUG_COMMIT',
		'SOURCE_VERSION',
		'GITHUB_SHA',
		'CI_COMMIT_SHA'
	];
	const saved: Record<string, string | undefined> = {};
	beforeEach(() => {
		for (const name of PLATFORM) {
			saved[name] = process.env[name];
			delete process.env[name];
		}
	});
	afterEach(() => {
		for (const name of PLATFORM)
			if (saved[name] === undefined) delete process.env[name];
			else process.env[name] = saved[name];
	});

	test('without one, warns once at init, saying how to set it, and sends no release of its own', async () => {
		start();
		client.info('a');
		client.info('b');
		await client.flush(2000);
		expect(release()).toHaveLength(1);
		expect(release()[0]).toContain('Kubernetes');
		const lines = JSON.parse((await ingest.waitFor('/v1/logs'))[0]!.body) as Record<
			string,
			unknown
		>[];
		expect(lines.every((l) => !('release' in l))).toBe(true);
	});

	test('with FITA_RELEASE, the option or the platform commit, there is no warning', () => {
		start({ release: '9f3c2ab' });
		expect(release()).toEqual([]);
		void client.close(100);
		process.env['GITHUB_SHA'] = 'abc';
		try {
			start();
			expect(release()).toEqual([]);
		} finally {
			delete process.env['GITHUB_SHA'];
		}
	});

	test('in development (nothing goes out) there is no warning', () => {
		start({ env: 'development' });
		expect(release()).toEqual([]);
	});
});

describe('errors', () => {
	test('go out in the Sentry envelope, with the chain and the user', async () => {
		start();
		const id = client.withUser('u_4932', () =>
			client.captureError(new Error('charge failed', { cause: new Error('gateway down') }), {
				order: 7
			})
		);
		await client.flush(2000);
		const [req] = await ingest.waitFor('/api/1/envelope/');
		expect(req!.headers['x-sentry-auth']).toContain(`sentry_key=${KEY}`);
		const [header, , body] = req!.body.split('\n');
		expect(JSON.parse(header!).event_id).toBe(id);
		const event = JSON.parse(body!);
		expect(event.exception.values.map((v: { value: string }) => v.value)).toEqual([
			'gateway down',
			'charge failed'
		]);
		expect(event).toMatchObject({
			platform: 'node',
			environment: 'production',
			user: { id: 'u_4932' },
			extra: { order: 7 }
		});
		expect(event.exception.values[1].mechanism).toEqual({ type: 'generic', handled: true });
		// no bundler, nothing to say about the map
		expect(event).not.toHaveProperty('debug_meta');
	});

	test("carry the file's debug id, and redaction leaves it alone", async () => {
		// without the dashes, an id with 16 digits that pass Luhn would look like a card
		const id = '41111111-1111-4111-8111-111111111111';
		vi.stubGlobal('_sentryDebugIds', { [new Error('from the bundler').stack!]: id });
		start();
		client.captureError(new Error('charge failed'));
		await client.flush(2000);
		const [req] = await ingest.waitFor('/api/1/envelope/');
		const event = JSON.parse(req!.body.split('\n')[2]!);
		const frame = event.exception.values[0].stacktrace.frames.at(-1);
		expect(frame.abs_path).toContain('client.test.ts');
		expect(event.debug_meta).toEqual({
			images: [{ type: 'sourcemap', code_file: frame.abs_path, debug_id: id }]
		});
	});
});

describe('an emoji broken in half', () => {
	const half = '\ud83d';
	// Fita rejects the whole request over a lone half: what arrives must have none
	const clean = (path: string) => {
		const got = ingest.received.filter((r) => r.path === path).map((r) => r.body);
		expect(got.length).toBeGreaterThan(0);
		for (const body of got) expect(body).not.toMatch(/\\ud[89a-f]/i);
		return got.join('');
	};

	test('what the app sends broken goes out with U+FFFD in every request', async () => {
		start({ service: `shop ${half}` });
		client.info(`half ${half}`, { [`field ${half}`]: `value ${half}` });
		client.track(`purchased ${half}`, { order: half });
		client.metric(`queue ${half}`, 1, { [`gateway ${half}`]: half });
		client.captureError(new Error(`failed ${half}`));
		expect(await client.flush(2000)).toBe(true);
		expect(clean('/v1/logs')).toContain('half \\ufffd');
		expect(clean('/v1/events')).toContain('purchased \\ufffd');
		expect(clean('/v1/metrics')).toContain('queue \\ufffd');
		const [, item, event] = clean('/api/1/envelope/').split('\n');
		expect(event).toContain('failed \\ufffd');
		expect(JSON.parse(item!).length).toBe(Buffer.byteLength(event!));
	});

	test('when the SDK cuts in the middle of an emoji, the whole emoji goes', async () => {
		start();
		client.track(`${'a'.repeat(199)}😀`);
		client.info(`${'a'.repeat(32 * 1024 - 1)}😀`);
		client.metric('queue', 1, { long: `${'a'.repeat(199)}😀` });
		await client.flush(2000);
		const [event] = JSON.parse(clean('/v1/events'));
		expect(event.name).toBe('a'.repeat(199));
		const [line] = JSON.parse(clean('/v1/logs'));
		expect(line.message).toBe(`${'a'.repeat(32 * 1024 - 1)}…`);
		expect(clean('/v1/metrics')).not.toContain('\\ufffd');
	});
});

describe('flags', () => {
	test('answer at once: the fallback until the rules arrive, and then the rule', async () => {
		ingest.rules = [toggle('new-checkout', [everyone])];
		start();
		expect(client.flag('new-checkout', false)).toBe(false);
		expect(await client.ready(2000)).toBe(true);
		expect(client.flag('new-checkout', false)).toBe(true);
		expect(client.flag('does-not-exist', true)).toBe(true);
	});

	test("a flag that is off returns the flag's fallback, and the variant and the configuration come out right", async () => {
		ingest.rules = [
			toggle('disabled', [everyone], false),
			{
				key: 'layout',
				kind: 'variants',
				variants: [{ key: 'old' }, { key: 'new' }],
				fallback: 'old',
				on: true,
				rules: [{ who: { kind: 'everyone' }, percent: 100, split: { new: 100 } }],
				rest: 'old'
			},
			{
				key: 'shipping',
				kind: 'config',
				variants: [
					{ key: 'standard', value: '199' },
					{ key: 'promo', value: '99' }
				],
				fallback: 'standard',
				on: true,
				rules: [],
				rest: 'promo'
			}
		];
		start();
		await client.ready(2000);
		expect(client.flag('disabled', true)).toBe(false);
		expect(client.variant('layout', 'old')).toBe('new');
		expect(client.variant('shipping', '0')).toBe('99');
	});

	test('inside withUser, the variant goes in the logs and the exposure goes out once per user', async () => {
		ingest.rules = [toggle('new-checkout', [everyone])];
		start();
		await client.ready(2000);
		client.withUser('u1', () => {
			client.flag('new-checkout', false);
			client.flag('new-checkout', false);
			client.info('inside');
		});
		client.withUser('u2', () => client.flag('new-checkout', false));
		await client.flush(2000);
		const [line] = JSON.parse((await ingest.waitFor('/v1/logs'))[0]!.body) as Record<
			string,
			unknown
		>[];
		expect(line).toMatchObject({ user_id: 'u1', 'flag.new-checkout': 'on' });
		const events = (await ingest.waitFor('/v1/events')).flatMap(
			(r) => JSON.parse(r.body) as Record<string, unknown>[]
		);
		const exposures = events.filter((e) => e['type'] === 'exposure');
		expect(exposures.map((e) => e['person_id'])).toEqual(['u1', 'u2']);
		expect(exposures[0]).toMatchObject({
			flag: 'new-checkout',
			variant: 'on',
			visitor_id: 'u1',
			session_id: 'server'
		});
	});

	test('a rule that did not change comes back as 304 through the ETag', async () => {
		ingest.rules = [toggle('a', [everyone])];
		start({ flagsIntervalMs: 1000 });
		await client.ready(2000);
		const got = await ingest.waitFor('/v1/flags/rules', 2);
		expect(got[1]!.headers['if-none-match']).toBe('"v1"');
		expect(client.flag('a', false)).toBe(true);
	});

	test('ready gives up at the timeout when Fita does not answer', async () => {
		ingest.status['/v1/flags/rules'] = 503;
		start();
		expect(await client.ready(100)).toBe(false);
		expect(client.flag('any', true)).toBe(true);
	});
});

describe('Analytics', () => {
	test("track and identify go out with the request's user", async () => {
		start();
		client.withUser('u9', () => {
			client.identify('u9', { email: 'ana@example.com', company: 'Shop X' });
			client.track('purchased', { revenue: 129.9 });
		});
		await client.flush(2000);
		const events = (await ingest.waitFor('/v1/events')).flatMap(
			(r) => JSON.parse(r.body) as Record<string, unknown>[]
		);
		expect(events[0]).toMatchObject({
			type: 'identify',
			person_id: 'u9',
			traits: { email: 'ana@example.com', company: 'Shop X' }
		});
		expect(events[1]).toMatchObject({
			type: 'event',
			name: 'purchased',
			properties: { revenue: 129.9 },
			person_id: 'u9'
		});
	});
});

describe("the SDK does not get in the app's way", () => {
	test('without a key, it stays off and warns once; the calls do nothing', async () => {
		client = createClient({ console: fakeConsole() });
		client.init({ console: false, flushOnExit: false, captureUncaught: false });
		client.info('nothing');
		expect(client.flag('x', true)).toBe(true);
		expect(await client.flush(100)).toBe(true);
		expect(warnings.join()).toContain('the SDK stays off');
	});

	test('refuses an HTTP host outside the machine itself, so the key does not cross the open network', () => {
		client = createClient({ console: fakeConsole() });
		client.init({
			key: KEY,
			host: 'http://collector.example',
			console: false,
			flushOnExit: false,
			captureUncaught: false
		});
		expect(warnings.join()).toContain('HTTPS');
	});

	test('warns when the public key is used on the server', () => {
		client = createClient({ console: fakeConsole() });
		client.init({
			key: 'fita_br_pub_test1234567890',
			host: ingest.url,
			console: false,
			flushOnExit: false,
			captureUncaught: false
		});
		expect(warnings.join()).toContain('secret key');
	});

	test('odd input and a beforeSend that throws take nothing down', async () => {
		start({
			beforeSend: () => {
				throw new Error('bug in the app');
			}
		});
		const loop: Record<string, unknown> = {};
		loop['self'] = loop;
		expect(() => {
			client.info(undefined as unknown as string, loop);
			client.captureError(null);
			client.track(42 as unknown as string);
			client.identify('');
			client.withUser('u', null as unknown as () => void);
		}).not.toThrow();
		await client.flush(2000);
		expect(warnings.join()).toContain('beforeSend');
	});

	test('a rejection from Fita warns once, with the reason, and the request is not repeated', async () => {
		ingest.status['/v1/logs'] = 401;
		start();
		client.info('a');
		await client.flush(2000);
		client.info('b');
		await client.flush(2000);
		expect(warnings.filter((w) => w.includes('key was rejected'))).toHaveLength(1);
		expect((await ingest.waitFor('/v1/logs', 2)).length).toBe(2);
	});

	test('in development it writes to the console and sends nothing', async () => {
		start({ env: 'development' });
		client.info('local');
		await client.flush(500);
		expect(ingest.received.filter((r) => r.path === '/v1/logs')).toHaveLength(0);
		expect(printed.join()).toContain('not sent');
	});

	test('the environment variable wins over the code', async () => {
		process.env['FITA_SERVICE'] = 'from-env';
		start({ service: 'from-code' });
		client.info('x');
		await client.flush(2000);
		const [line] = JSON.parse((await ingest.waitFor('/v1/logs'))[0]!.body) as Record<
			string,
			unknown
		>[];
		expect(line!['service']).toBe('from-env');
	});

	test('after close, nothing goes out', async () => {
		start();
		await client.close(500);
		client.info('after');
		await client.flush(200);
		expect(ingest.received.filter((r) => r.path === '/v1/logs')).toHaveLength(0);
	});
});

describe('the configuration', () => {
	const firstLog = async () =>
		(JSON.parse((await ingest.waitFor('/v1/logs'))[0]!.body) as Record<string, unknown>[])[0]!;

	test("a region other than the key's: the key's is used, with a warning", async () => {
		const asked: string[] = [];
		client = createClient({
			console: fakeConsole(),
			fetch: (async (url: string) => {
				asked.push(url);
				return new Response('{"flags":[]}');
			}) as unknown as typeof fetch
		});
		client.init({ key: KEY, region: 'us', console: false, flushOnExit: false });
		await client.ready(200);
		expect(warnings.join()).toContain("the key is from br: using the key's");
		expect(asked[0]).toMatch(/^https:\/\/in-br\.fita\.sh\//);
	});

	test("a region that does not exist becomes a warning, and one equal to the key's warns about nothing", () => {
		start({ region: 'xx' as never });
		expect(warnings.join()).toContain('the region "xx" does not exist');
		warnings.length = 0;
		void client.close(100);
		start({ region: 'br', release: 'v1' });
		expect(warnings).toEqual([]);
	});

	test('batch: the maximum number of items sends before the interval, and a value out of range becomes the limit', async () => {
		start({ batch: { intervalMs: 60_000, maxItems: 2, maxBytes: 10 * 1024 * 1024 } });
		expect(warnings.join()).toContain('batch.maxBytes goes from 1024 to 1048576');
		client.info('a');
		client.info('b');
		client.info('c');
		const [first] = await ingest.waitFor('/v1/logs', 1, 1000);
		expect(JSON.parse(first!.body)).toHaveLength(2);
	});

	test('batch.intervalMs below 0.1 s becomes 0.1 s', () => {
		start({ batch: { intervalMs: 1 } });
		expect(warnings.join()).toContain('batch.intervalMs goes from 100 to 60000: using 100');
	});

	test('the service without the option: OTEL_SERVICE_NAME, then package.json', async () => {
		process.env['OTEL_SERVICE_NAME'] = 'from-otel';
		try {
			start({ service: undefined });
			client.info('x');
			await client.flush(2000);
			expect((await firstLog())['service']).toBe('from-otel');
		} finally {
			delete process.env['OTEL_SERVICE_NAME'];
		}
	});

	test("the service with nothing set: the name in the app's package.json", async () => {
		const npm = process.env['npm_package_name'];
		delete process.env['npm_package_name'];
		try {
			start({ service: undefined });
			client.info('x');
			await client.flush(2000);
			// vitest runs from the root of js/, whose package.json is called fita-sdk-js
			expect((await firstLog())['service']).toBe('fita-sdk-js');
		} finally {
			if (npm !== undefined) process.env['npm_package_name'] = npm;
		}
	});

	test('logLevel: info in production, debug elsewhere, and one that does not exist becomes the default with a warning', async () => {
		start({ logLevel: 'everything' as never });
		expect(warnings.join()).toContain('the logLevel "everything" does not exist');
		client.debug('stays');
		client.info('goes');
		await client.flush(2000);
		expect((await firstLog())['message']).toBe('goes');
	});

	test('sampleRate: FITA_SAMPLE_RATE wins over init, and the tracing package reads it through the link', () => {
		const SINK = Symbol.for('fita.sh/node');
		const registry = globalThis as unknown as Record<symbol, { sampleRate(): unknown }>;
		start({ sampleRate: 0.25 });
		expect(registry[SINK]!.sampleRate()).toBe(0.25);
		void client.close(100);
		process.env['FITA_SAMPLE_RATE'] = '0.5';
		start({ sampleRate: 0.25 });
		expect(registry[SINK]!.sampleRate()).toBe(0.5);
		void client.close(100);
		delete process.env['FITA_SAMPLE_RATE'];
		start({ sampleRate: 7 });
		expect(registry[SINK]!.sampleRate()).toBe(1);
	});
});

describe('each error only once', () => {
	test('the same error sent twice goes out once, with the same id', async () => {
		start();
		const error = new Error('gateway down');
		const first = client.captureError(error);
		expect(client.captureError(error)).toBe(first);
		await client.flush(2000);
		await new Promise((r) => setTimeout(r, 100));
		expect(ingest.received.filter((r) => r.path === '/api/1/envelope/')).toHaveLength(1);
	});

	test('an error that leaves withUser carries the user and the flags to whoever catches it outside', async () => {
		ingest.rules = [toggle('new-checkout', [everyone])];
		start();
		await client.ready(2000);
		let caught: unknown;
		await client
			.withUser('u_4932', async () => {
				client.flag('new-checkout', false);
				throw new Error('gateway down');
			})
			.catch((error: unknown) => (caught = error));
		client.captureError(caught);
		const [req] = await ingest.waitFor('/api/1/envelope/');
		const event = JSON.parse(req!.body.split('\n')[2]!) as Record<string, any>;
		expect(event['user']).toEqual({ id: 'u_4932' });
		expect(event['tags']['flag.new-checkout']).toBe('on');
	});

	test('withUser returns the same result, and the rejection stays unhandled if the app does not handle it', async () => {
		start();
		expect(client.withUser('u_1', () => 7)).toBe(7);
		await expect(client.withUser('u_1', async () => 8)).resolves.toBe(8);
		expect(() =>
			client.withUser('u_1', () => {
				throw new Error('synchronous');
			})
		).toThrow('synchronous');
		const unhandled: unknown[] = [];
		const listener = (reason: unknown) => unhandled.push(reason);
		process.on('unhandledRejection', listener);
		try {
			void client.withUser('u_1', async () => {
				throw new Error('nobody handled it');
			});
			await new Promise((r) => setTimeout(r, 50));
			expect(unhandled.map((e) => (e as Error).message)).toEqual(['nobody handled it']);
		} finally {
			process.removeListener('unhandledRejection', listener);
		}
	});
});

describe('the link with the tracing package', () => {
	const TRACING = Symbol.for('fita.sh/node-tracing');
	const SINK = Symbol.for('fita.sh/node');
	const registry = globalThis as unknown as Record<symbol, unknown>;
	let calls: string[];

	beforeEach(() => {
		calls = [];
		registry[TRACING] = {
			current: () => ({ traceId: 'a'.repeat(32), spanId: 'b'.repeat(16) }),
			onFlag: (name: string, variant: string) => calls.push(`flag ${name}=${variant}`),
			onUser: (id: string) => calls.push(`user ${id}`),
			onError: () => calls.push('error'),
			suppress: <T>(fn: () => T): T => {
				calls.push('suppress');
				return fn();
			},
			flush: async () => {
				calls.push('flush');
			}
		};
	});
	afterEach(() => {
		delete registry[TRACING];
	});

	test('log and error carry the trace; the flag, the user and the error go to the span', async () => {
		ingest.rules = [toggle('new-checkout', [everyone])];
		start();
		await client.ready(2000);
		client.withUser('u1', () => {
			client.flag('new-checkout', false);
			client.info('inside');
			client.captureError(new Error('failed'));
		});
		await client.flush(2000);
		expect(calls).toEqual(
			expect.arrayContaining(['user u1', 'flag new-checkout=on', 'error', 'flush'])
		);
		const [line] = JSON.parse((await ingest.waitFor('/v1/logs'))[0]!.body) as Record<
			string,
			unknown
		>[];
		expect(line).toMatchObject({ trace_id: 'a'.repeat(32), span_id: 'b'.repeat(16) });
		const event = JSON.parse((await ingest.waitFor('/api/1/envelope/'))[0]!.body.split('\n')[2]!);
		expect(event.contexts.trace).toEqual({ trace_id: 'a'.repeat(32), span_id: 'b'.repeat(16) });
	});

	test('flush(Infinity) waits for the spans still in the batch', async () => {
		start();
		const sink = registry[SINK] as { sendSpans(r: Record<string, unknown>): void };
		(registry[TRACING] as Record<string, unknown>)['flush'] = async () => {
			await new Promise((r) => setTimeout(r, 50));
			sink.sendSpans({ resource: { attributes: [] }, scopeSpans: [] });
		};
		expect(await client.flush(Infinity)).toBe(true);
		expect(ingest.received.map((r) => r.path)).toContain('/v1/traces');
	});

	test('every request from the SDK runs outside tracing', async () => {
		start();
		client.info('x');
		await client.flush(2000);
		await ingest.waitFor('/v1/logs');
		// the flag rules and the logs request went through suppress
		expect(calls.filter((c) => c === 'suppress').length).toBeGreaterThanOrEqual(2);
	});

	test('the delivery point sends the redacted spans to /v1/traces, and goes away on close', async () => {
		start();
		const sink = registry[SINK] as {
			sendSpans(r: Record<string, unknown>): void;
			clean(a: Record<string, unknown>): Record<string, unknown>;
			resource(): Record<string, unknown>;
		};
		expect(sink.resource()).toMatchObject({ service: 'checkout', env: 'production' });
		expect(
			sink.clean({
				'url.full': 'https://x/cb?token=abc',
				'http.request.header.authorization': 'Bearer y'
			})
		).toEqual({
			'url.full': 'https://x/cb?token=[redacted]',
			'http.request.header.authorization': '[redacted]'
		});
		sink.sendSpans({ resource: { attributes: [] }, scopeSpans: [] });
		await client.flush(2000);
		const [req] = await ingest.waitFor('/v1/traces');
		expect(req!.headers.authorization).toBe(`Bearer ${KEY}`);
		expect(JSON.parse(req!.body)).toEqual({
			resourceSpans: [{ resource: { attributes: [] }, scopeSpans: [] }]
		});
		await client.close(500);
		expect(registry[SINK]).toBeUndefined();
	});

	test('a defect in the tracing package does not reach the app', async () => {
		registry[TRACING] = {
			current: () => {
				throw new Error('broken');
			},
			onFlag: () => {
				throw new Error('broken');
			},
			onUser: () => {
				throw new Error('broken');
			},
			onError: () => {
				throw new Error('broken');
			},
			suppress: <T>(fn: () => T): T => fn()
		};
		start();
		expect(() =>
			client.withUser('u1', () => {
				client.flag('x', false);
				client.info('ok');
				client.captureError(new Error('e'));
			})
		).not.toThrow();
		await client.flush(2000);
		await ingest.waitFor('/v1/logs');
	});
});

test('the version in the code is the one in package.json', () => {
	const pkg = JSON.parse(readFileSync(new URL('../package.json', import.meta.url), 'utf8')) as {
		version: string;
	};
	expect(VERSION).toBe(pkg.version);
});
