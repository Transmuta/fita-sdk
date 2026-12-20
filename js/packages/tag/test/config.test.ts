import { describe, expect, it } from 'vitest';
import { readTag } from '../src/config.ts';

const attrs = (values: Record<string, string>) => ({
	getAttribute: (name: string) => values[name] ?? null
});

describe('readTag', () => {
	it('reads the key, the host, the environment and the replay from the tag', () => {
		expect(
			readTag(
				attrs({
					'data-key': 'fita_br_pub_abc',
					'data-host': 'http://127.0.0.1:8080/',
					'data-env': 'staging',
					'data-release': '2.14.1',
					'data-replay-sample-rate': '0.5',
					'data-replay-on-error': '0'
				})
			)
		).toEqual({
			options: {
				key: 'fita_br_pub_abc',
				host: 'http://127.0.0.1:8080',
				env: 'staging',
				release: '2.14.1',
				consent: 'granted',
				console: 'warn'
			},
			replay: { sampleRate: 0.5, onError: 0, maskAllText: true, blockAllMedia: true }
		});
	});

	it("with the key only: the region's host, 10% of visits recorded and every visit with an error", () => {
		expect(readTag(attrs({ 'data-key': 'fita_br_pub_abc' }))).toEqual({
			options: {
				key: 'fita_br_pub_abc',
				host: undefined,
				env: undefined,
				release: undefined,
				consent: 'granted',
				console: 'warn'
			},
			replay: { sampleRate: 0.1, onError: 1, maskAllText: true, blockAllMedia: true }
		});
	});

	it('data-replay="off" turns replay off, and a sample rate outside 0 to 1 becomes the limit', () => {
		expect(readTag(attrs({ 'data-key': 'fita_br_pub_abc', 'data-replay': 'off' }))?.replay).toBe(
			null
		);
		const replay = (rate: string) =>
			readTag(attrs({ 'data-key': 'fita_br_pub_abc', 'data-replay-sample-rate': rate }))?.replay;
		expect(replay('7')?.sampleRate).toBe(1);
		expect(replay('-1')?.sampleRate).toBe(0);
		expect(replay('half')?.sampleRate).toBe(0.1);
	});

	it('data-traces="off" turns browser traces off on this site; without it, Fita decides', () => {
		const traces = (values: Record<string, string>) =>
			readTag(attrs({ 'data-key': 'fita_br_pub_abc', ...values }))?.options.traces;
		expect(traces({ 'data-traces': 'off' })).toBe(false);
		expect(traces({})).toBeUndefined();
	});

	it('data-mask-text and data-block-media set to "false" show the text and the media', () => {
		expect(
			readTag(
				attrs({
					'data-key': 'fita_br_pub_abc',
					'data-mask-text': 'false',
					'data-block-media': 'false'
				})
			)?.replay
		).toMatchObject({ maskAllText: false, blockAllMedia: false });
	});

	it('data-replay-pages and data-replay-ignore-pages read the paths, separated by commas or spaces', () => {
		expect(
			readTag(
				attrs({
					'data-key': 'fita_br_pub_abc',
					'data-replay-pages': '/checkout/*, /product/*',
					'data-replay-ignore-pages': '/account/*  /admin/*'
				})
			)?.replay
		).toMatchObject({
			pages: ['/checkout/*', '/product/*'],
			ignorePages: ['/account/*', '/admin/*']
		});
		const replay = readTag(attrs({ 'data-key': 'fita_br_pub_abc' }))?.replay;
		expect(replay?.pages).toBeUndefined();
		expect(replay?.ignorePages).toBeUndefined();
	});

	it('data-consent="pending" holds until consent, and data-console chooses what goes', () => {
		const tag = (values: Record<string, string>) =>
			readTag(attrs({ 'data-key': 'fita_br_pub_abc', ...values }))?.options;
		expect(tag({ 'data-consent': 'pending' })?.consent).toBe('pending');
		expect(tag({ 'data-consent': 'anything' })?.consent).toBe('granted');
		expect(tag({ 'data-console': 'all' })?.console).toBe('all');
		expect(tag({ 'data-console': 'off' })?.console).toBe(false);
	});

	it('without a key, or with the secret key, the tag stays off', () => {
		expect(readTag(null)).toBe(null);
		expect(readTag(attrs({}))).toBe(null);
		expect(readTag(attrs({ 'data-key': '  ' }))).toBe(null);
		expect(readTag(attrs({ 'data-key': 'fita_br_sec_abc' }))).toBe(null);
	});

	it('the newer options as attributes: region, service, level, visit sampling, Web Vitals, breadcrumbs and batch', () => {
		expect(
			readTag(
				attrs({
					'data-key': 'fita_br_pub_abc',
					'data-region': 'br',
					'data-service': 'shop',
					'data-log-level': 'warn',
					'data-session-sample-rate': '0.25',
					'data-vitals': 'false',
					'data-breadcrumbs': 'off',
					'data-batch-interval-ms': '5000',
					'data-batch-max-items': '20'
				})
			)?.options
		).toMatchObject({
			region: 'br',
			service: 'shop',
			logLevel: 'warn',
			sessionSampleRate: 0.25,
			vitals: false,
			breadcrumbs: false,
			batch: { intervalMs: 5000, maxItems: 20 }
		});
	});

	it("without the newer attributes, none of them goes in (the SDK's default applies)", () => {
		const options = readTag(attrs({ 'data-key': 'fita_br_pub_abc' }))!.options;
		for (const name of [
			'region',
			'service',
			'logLevel',
			'sessionSampleRate',
			'vitals',
			'breadcrumbs',
			'batch'
		])
			expect(options).not.toHaveProperty(name);
		expect(
			readTag(attrs({ 'data-key': 'fita_br_pub_abc', 'data-session-sample-rate': 'half' }))!.options
				.sessionSampleRate
		).toBe(1);
	});
});
