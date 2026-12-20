// @vitest-environment happy-dom
// The visit's timeline (errors, the console, requests, the page) carries the site's text, and goes through the same
// redaction as the logs: the recording is not a way out for a credential.
import { afterEach, beforeEach, expect, it, vi } from 'vitest';

const events: { data: { payload: Record<string, unknown> } }[] = [];
vi.mock('@rrweb/record', () => {
	const record = (o: { emit: (event: unknown) => void }) => {
		const now = Date.now();
		o.emit({ type: 4, timestamp: now, data: { href: location.href, width: 1, height: 1 } });
		return () => {};
	};
	record.addCustomEvent = (_tag: string, payload: Record<string, unknown>) =>
		void events.push({ data: { payload } });
	record.takeFullSnapshot = () => {};
	return { record };
});

import { replay } from '../src/index.ts';

let stop: (() => void) | undefined;
beforeEach(() => {
	events.length = 0;
	localStorage.clear();
	(window as unknown as { happyDOM: { setURL(url: string): void } }).happyDOM.setURL(
		'https://shop.example/back/529.982.247-25?token=must-not-leak'
	);
});
afterEach(() => stop?.());

it('the error, the console and the URL go out without the credential and without the CPF', async () => {
	const bodies: string[] = [];
	navigator.sendBeacon = (_url, body) => {
		void (body as Blob).text().then((text) => bodies.push(text));
		return true;
	};
	const recording = replay({ sampleRate: 1 }).start({
		key: 'fita_br_pub_test1234567890',
		host: 'https://in-br.fita.sh',
		env: 'production',
		visit: { sessionId: 's1', visitorId: 'v1', startedAt: Date.now(), isNew: true },
		personId: null,
		settings: undefined,
		warn: () => {}
	})!;
	stop = () => recording.stop(true);
	recording.error?.('failed with Bearer must-not-leak-123');
	console.warn('cpf 529.982.247-25 at /cb?code=must-not-leak');
	const facts = JSON.stringify(events.map((e) => e.data.payload));
	expect(facts).toContain('failed with Bearer [redacted]');
	expect(facts).toContain('cpf [redacted] at /cb?code=[redacted]');
	expect(facts).toContain('/back/[redacted]');
	expect(facts).not.toMatch(/must-not-leak|529\.982/);

	// and the whole chunk, with the page's URL in the envelope and in the snapshot
	recording.flush();
	await vi.waitFor(() => expect(bodies).toHaveLength(1));
	expect(JSON.parse(bodies[0]!)).toMatchObject({
		url: 'https://shop.example/back/[redacted]?token=[redacted]',
		path: '/back/[redacted]'
	});
	expect(bodies[0]).not.toMatch(/must-not-leak|529\.982/);
});
