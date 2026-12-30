import { describe, expect, test } from 'vitest';

import { makePolicy, redact, redactItem, redactText, REDACTED, textOf } from '../src/redact.ts';

const check = makePolicy();

describe('what never leaves the app', () => {
	test('a field with a secret name, in any spelling', () => {
		const out = redact(
			{
				senha: '1',
				accessToken: 'a',
				'X-Api-Key': 'b',
				user_password: 'c',
				Authorization: 'd',
				order: 7
			},
			check
		);
		expect(out).toEqual({
			senha: REDACTED,
			accessToken: REDACTED,
			'X-Api-Key': REDACTED,
			user_password: REDACTED,
			Authorization: REDACTED,
			order: 7
		});
	});

	test('the list of extra fields: the name and the expression are added, and the defaults stay', () => {
		const custom = makePolicy(['enrollment', /^internal_/]);
		expect(redact({ enrollment: 1, internal_x: 2, password: 3, name: 'a' }, custom)).toEqual({
			enrollment: REDACTED,
			internal_x: REDACTED,
			password: REDACTED,
			name: 'a'
		});
	});

	test('valid CPF and CNPJ, with and without punctuation, become [redacted]; any other number stays', () => {
		expect(redactText('cpf 529.982.247-25 and 52998224725', check)).toBe(
			`cpf ${REDACTED} and ${REDACTED}`
		);
		expect(redactText('cnpj 11.222.333/0001-81', check)).toBe(`cnpj ${REDACTED}`);
		expect(redactText('order 12345678901', check)).toBe('order 12345678901');
		expect(redactText('phone 11987654321', check)).toBe('phone 11987654321');
	});

	test('a card that passes Luhn becomes [redacted]', () => {
		expect(redactText('card 4111 1111 1111 1111 ok', check)).toBe(`card ${REDACTED} ok`);
		expect(redactText('4111-1111-1111-1112', check)).toBe('4111-1111-1111-1112');
	});

	test('an address parameter with a secret name', () => {
		expect(redactText('GET /cb?code=abc&state=1&access_token=xyz', check)).toBe(
			`GET /cb?code=${REDACTED}&state=1&access_token=${REDACTED}`
		);
	});

	test('never throws: cycle, getter that throws, BigInt, function, error and depth', () => {
		const loop: Record<string, unknown> = { a: 1 };
		loop['self'] = loop;
		const evil = Object.defineProperty({}, 'x', {
			enumerable: true,
			get() {
				throw new Error('no');
			}
		});
		let deep: Record<string, unknown> = {};
		const root = deep;
		for (let i = 0; i < 20; i++) deep = deep['n'] = {};
		const out = redact(
			{ loop, evil, big: 10n, fn: () => 1, err: new Error('failed'), root },
			check
		) as Record<string, unknown>;
		expect((out['loop'] as Record<string, unknown>)['self']).toBe('[circular]');
		expect(out['evil']).toBe('[unreadable]');
		expect(out['big']).toBe('10');
		expect('fn' in out).toBe(false);
		expect((out['err'] as Record<string, unknown>)['message']).toBe('failed');
		expect(JSON.stringify(out)).toContain('[…]');
	});

	test('the same object in two places is not a cycle', () => {
		const shared = { x: 1 };
		expect(redact({ a: shared, b: shared }, check)).toEqual({ a: { x: 1 }, b: { x: 1 } });
	});

	test('huge text is cut', () => {
		const out = redactText('a'.repeat(40_000), check);
		expect(out.length).toBeLessThan(33_000);
	});

	test('allow lets through an exact name among those hidden by default, and only that one', () => {
		const policy = makePolicy({ allow: ['discard', 'card_brand'] });
		expect(redact({ discard: 1, card_brand: 'visa', card_number: 'x', cpf: 'y' }, policy)).toEqual({
			discard: 1,
			card_brand: 'visa',
			card_number: REDACTED,
			cpf: REDACTED
		});
	});

	test('allow lets a credential through by its exact name, and says which', () => {
		const policy = makePolicy({ allow: ['password', 'X-Api-Key', 'cpf'] });
		expect(policy.released).toEqual(['password', 'X-Api-Key']);
		expect(redact({ password: 1, 'X-Api-Key': 2, cpf: 3, old_password: 4 }, policy)).toEqual({
			password: 1,
			'X-Api-Key': 2,
			cpf: 3,
			old_password: REDACTED
		});
	});

	test('patterns: false leaves CPF, CNPJ and cards in the text, but never the secret in an address', () => {
		const policy = makePolicy({ patterns: false });
		expect(redact({ msg: 'cpf 529.982.247-25 at /cb?token=abc' }, policy)).toEqual({
			msg: `cpf 529.982.247-25 at /cb?token=${REDACTED}`
		});
	});

	test('what never leaves includes private keys, credentials and CSRF', () => {
		expect(redact({ private_key: 1, aws_credentials: 2, 'x-csrf-token': 3, ok: 4 }, check)).toEqual(
			{
				private_key: REDACTED,
				aws_credentials: REDACTED,
				'x-csrf-token': REDACTED,
				ok: 4
			}
		);
	});

	test("the SDK's own envelope goes through whole (session, visitor, user)", () => {
		const event = {
			type: 'event',
			session_id: 's',
			visitor_id: 'v',
			person_id: 'p',
			name: 'purchased'
		};
		expect(redact(event, check)).toEqual(event);
	});
});

// the rule is in the contract (objects); here, what the cases there don't show
describe('an object the app already sent as text', () => {
	test.each([
		[
			'a field glued to the end of another',
			`password:"a"token:"b"`,
			`password:"${REDACTED}"token:"${REDACTED}"`
		],
		['a value that is only the quote', `{"password":"`, `{"password":"${REDACTED}`],
		["a name's quote that is not the same", `{"password':'x'}`, `{"password':'x'}`],
		['the bracket without the name inside', `password] => x`, `password] => x`],
		['the arrow followed by an equals sign', `{password=>=x}`, `{password=>=x}`],
		['a quoted parameter that is not a secret field', `code="a" key='b'`, `code="a" key='b'`],
		[
			'a stray backslash after the equals sign does not protect the secret',
			`?token=\\abc`,
			`?token=${REDACTED}`
		],
		['nor does the start of [redacted]', `?token=${REDACTED}abc`, `?token=${REDACTED}`]
	])('%s', (_name, input, expected) => {
		expect(redactText(input, check)).toBe(expected);
	});

	test('applies to the field name and to every text inside an object', () => {
		const inner = JSON.stringify({ password: 'x', id: 7 });
		const clean = `{"password":"${REDACTED}","id":7}`;
		// the name that contains "password" hides the value too
		expect(redact({ body: [inner], [inner]: 1 }, check)).toEqual({
			body: [clean],
			[clean]: REDACTED
		});
	});

	test.each([
		['backslashes with a name in the middle', '\\a', ''],
		['backslashes in the name of a quoted field', '\\', '"password'],
		['spaces after the name', ' ', 'password'],
		['letters', 'a', ''],
		['brackets inside a secret', '[', '{"password":'],
		['spaces at the end of a value', ' ', '{password=x'],
		['ordinary fields', 'a:b,', '']
	])('the time is linear: %s', (_name, piece, before) => {
		const text = before + piece.repeat(32_000 / piece.length);
		const started = performance.now();
		redactText(text, check);
		expect(performance.now() - started).toBeLessThan(200);
	});
});

describe('the cap of 200 fields in a log', () => {
	const many = (n: number) => Object.fromEntries(Array.from({ length: n }, (_, i) => [`c${i}`, i]));
	const own = {
		service: 's',
		env: 'e',
		release: '1',
		user_id: 'u',
		trace_id: 'a'.repeat(32),
		span_id: 'b'.repeat(16),
		'flag.new': 'on',
		screen: 'Home',
		url: 'https://shop.example/',
		dt: '2026-01-01T00:00:00.000Z',
		level: 'info',
		message: 'm',
		logger: 'pino'
	};

	test("counts only the app's: the SDK's all go, whether they come before or after", () => {
		for (const data of [
			{ ...many(250), ...own },
			{ ...own, ...many(250) }
		])
			expect(redactItem('log', data, check)).toEqual({ ...many(200), ...own });
	});

	test('inside a field, and in another type of item, the cap counts them all', () => {
		const inside = redactItem('log', { x: { ...many(250), message: 'm' } }, check) as { x: object };
		expect(inside.x).toEqual(many(200));
		expect(redactItem('event', { ...many(250), message: 'm' }, check)).toEqual(many(200));
	});
});

// redaction runs inside the app's call: what the app sends must not hold up the thread
describe('an endless value does not hang the app', () => {
	const fast = (value: unknown) => {
		const started = performance.now();
		const out = redact(value, check);
		expect(performance.now() - started).toBeLessThan(1000);
		return out;
	};

	test('a sparse list, with billions of positions', () => {
		const sparse: number[] = [7];
		sparse[4_000_000_000] = 8;
		expect(fast(sparse)).toEqual([7, ...Array<null>(99).fill(null)]);
	});

	test('a list, a Set and a Map that never end', () => {
		function* endless() {
			for (let i = 0; ; i++) yield i;
		}
		const list = Object.assign([], { [Symbol.iterator]: endless });
		const set = Object.assign(new Set(), { [Symbol.iterator]: endless });
		const map = Object.assign(new Map(), {
			*entries() {
				for (let i = 0; ; i++) yield [`k${i}`, i];
			}
		});
		expect(fast(list)).toHaveLength(100);
		expect(fast(set)).toHaveLength(100);
		expect(Object.keys(fast(map) as object)).toHaveLength(200);
	});

	test('a graph where everything points to everything', () => {
		const nodes = Array.from({ length: 12 }, (_, id) => ({ id, links: [] as unknown[] }));
		for (const node of nodes) node.links = nodes;
		const direct = Array.from({ length: 12 }, (): Record<string, unknown> => ({}));
		for (const node of direct) direct.forEach((other, i) => (node[`n${i}`] = other));
		fast({ password: 'x', nodes });
		expect(JSON.stringify(fast(direct[0]))).toContain('[…]');
	});
});

test('a name one policy has already seen is still decided by the options of another', () => {
	const [plain, open, closed] = [
		makePolicy(),
		makePolicy({ allow: ['api_token'] }),
		makePolicy({ fields: ['order'] })
	];
	for (let round = 0; round < 2; round++) {
		expect([plain, open, closed].map((p) => p.isSecretName('api_token', 'x'))).toEqual([
			true,
			false,
			true
		]);
		expect([plain, open, closed].map((p) => p.isSecretName('order', 'x'))).toEqual([
			false,
			false,
			true
		]);
		// more names than are kept, and the answers don't change
		for (let i = 0; i < 1500; i++) expect(plain.isSecretName(`n${i}`, 'x')).toBe(false);
	}
});

describe("textOf: the app's value as text", () => {
	test('an object comes out redacted by field name, and the rest as JavaScript writes it', () => {
		expect(textOf({ password: 'x', account: { order: 7, cvv: 1 } }, check)).toBe(
			`{"password":"${REDACTED}","account":{"order":7,"cvv":"${REDACTED}"}}`
		);
		expect(textOf([{ token: 'x' }], check)).toBe(`[{"token":"${REDACTED}"}]`);
		expect(['a', 7, NaN, undefined, null, true, 10n].map((v) => textOf(v, check))).toEqual([
			'a',
			'7',
			'NaN',
			'undefined',
			'null',
			'true',
			'10'
		]);
	});

	test('what does not become JSON becomes text, and what does not even become text does not throw', () => {
		const loop: Record<string, unknown> = { password: 'x' };
		loop['self'] = loop;
		expect(textOf(loop, check)).toBe('[object Object]');
		const dead = Object.create(null) as Record<string, unknown>;
		dead['self'] = dead;
		expect(textOf(dead, check)).toBe('[unreadable]');
	});
});
