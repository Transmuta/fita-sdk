import { describe, expect, test } from 'vitest';

import { parseKey, regionHost, safeHost } from '../src/keys.ts';

describe('the key and the host', () => {
	test('the key says the region and the kind', () => {
		expect(parseKey('fita_br_sec_abc12345XYZ')).toEqual({
			value: 'fita_br_sec_abc12345XYZ',
			region: 'br',
			kind: 'secret'
		});
		expect(parseKey(' fita_us_pub_abc12345 ')).toEqual({
			value: 'fita_us_pub_abc12345',
			region: 'us',
			kind: 'public'
		});
	});

	test('a public API, empty or odd key is refused', () => {
		expect(parseKey('fita_br_api_abc12345')).toHaveProperty('error');
		expect(parseKey('')).toHaveProperty('error');
		expect(parseKey(undefined)).toHaveProperty('error');
		expect(parseKey('sk_live_123')).toHaveProperty('error');
	});

	test('the body of the key is capped at 200 characters', () => {
		expect(parseKey(`fita_br_sec_${'a'.repeat(200)}`)).not.toHaveProperty('error');
		expect(parseKey(`fita_br_sec_${'a'.repeat(201)}`)).toHaveProperty('error');
	});

	test('HTTPS only, except for the machine itself; no user, password, query or fragment', () => {
		expect(safeHost('https://collector.internal.example/fita/')).toBe(
			'https://collector.internal.example/fita'
		);
		expect(safeHost('http://localhost:8080')).toBe('http://localhost:8080');
		expect(safeHost('http://127.0.0.1:8080/')).toBe('http://127.0.0.1:8080');
		expect(safeHost('http://collector.example')).toBeNull();
		expect(safeHost('https://u:s@collector.example')).toBeNull();
		expect(safeHost('https://collector.example?x=1')).toBeNull();
		expect(safeHost('ftp://collector.example')).toBeNull();
		expect(safeHost('not an address')).toBeNull();
		expect(regionHost('br')).toBe('https://in-br.fita.sh');
	});
});
