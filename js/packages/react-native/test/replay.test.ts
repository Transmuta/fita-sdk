// The session recording is another package (../react-native-replay): what this one tells it, and when.
import { expect, test, vi } from 'vitest';

import type { Options, Replay } from '../src/types.ts';
import { boom, Phone, PUB, settled } from './helpers.ts';

function record(isHere = true): { replay: Replay; told: [string, ...unknown[]][] } {
	const told: [string, ...unknown[]][] = [];
	return {
		told,
		replay: {
			isHere,
			start: () => void told.push(['start']),
			visit: (of) => void told.push(['visit', of]),
			failed: (...a) => void told.push(['failed', ...a]),
			off: () => void told.push(['off'])
		}
	};
}

function open(o: Partial<Options> = {}) {
	const phone = new Phone();
	const { replay, told } = record();
	const fita = phone.start({ replay, ...o });
	return { phone, told, fita };
}

const visits = (told: [string, ...unknown[]][]) =>
	told.filter(([what]) => what === 'visit').map(([, of]) => of as Record<string, unknown> | null);

test('the recording gets the visit of the events, and only then starts', async () => {
	const { phone, told, fita } = open();
	expect(told.map(([what]) => what)).toEqual(['visit', 'start']);
	fita.track('purchased');
	await fita.flush();
	const [event] = phone.events('event').filter((e) => e['name'] === 'purchased');
	const stored = JSON.parse(phone.disk.get('session')!) as { started: number };
	expect(visits(told)).toEqual([
		{
			visitorId: event!['visitor_id'],
			sessionId: event!['session_id'],
			startedAt: stored.started
		}
	]);
});

test('without consent it is of nobody; granted and withdrawn, it hears right away', () => {
	const { told, fita } = open({ consent: 'pending' });
	expect(visits(told)).toEqual([null]);
	fita.consent(true);
	expect(visits(told)[1]).toMatchObject({ visitorId: expect.any(String) });
	fita.consent(false);
	expect(visits(told)[2]).toBeNull();
});

test('each return of the app says which visit it is, also when it is another one', () => {
	vi.useFakeTimers({ toFake: ['Date'] });
	try {
		const { phone, told } = open();
		phone.goes('background');
		phone.goes('active');
		phone.goes('background');
		vi.setSystemTime(Date.now() + 31 * 60_000);
		phone.goes('active');
		const [first, same, other] = visits(told);
		expect(same).toEqual(first);
		expect(other!['visitorId']).toBe(first!['visitorId']);
		expect(other!['sessionId']).not.toBe(first!['sessionId']);
		expect(other!['startedAt']).toBe(Date.now());
	} finally {
		vi.useRealTimers();
	}
});

test('an error goes once, already redacted, with its place; one that does not go is not told', () => {
	const { told, fita } = open({
		ignoreErrors: ['boring'],
		beforeSend: (item) => (JSON.stringify(item).includes('dropped') ? null : item)
	});
	const error = new Error('refused, password=hunter2');
	error.stack = `Error: refused\n    at pay (address at index.android.bundle:1:2345)\n    at then (address at InternalBytecode.js:1:9)`;
	fita.captureError(error);
	fita.captureError(error);
	fita.captureError(new Error('boring'));
	fita.captureError(new Error('dropped'));
	expect(told.filter(([what]) => what === 'failed')).toEqual([
		['failed', 'Error: refused, password=[redacted]', 'index.android.bundle:1:2345']
	]);
});

test('an event the app emptied still goes, with nothing to say', () => {
	const { told, fita } = open({
		beforeSend: (item) => ({ ...item, data: { ...item.data, exception: 'gone' } })
	});
	fita.captureError(new Error('x'));
	expect(told.at(-1)).toEqual(['failed', '', '']);
});

test('closing the SDK stops it before what is waiting leaves', async () => {
	const { phone, told, fita } = open();
	await settled();
	phone.answer = () => new Promise(() => {});
	fita.info('waiting');
	const closing = fita.close(20);
	expect(told.at(-1)).toEqual(['off']);
	await closing;
	expect(phone.told.at(-1)).toEqual(['close']);
});

test('the native SDK gets the key for it, also with the crashes off', () => {
	const native = (o: Partial<Options>) => {
		const phone = new Phone();
		phone.start(o);
		return phone.told.find(([what]) => what === 'startNative')![1] as Record<string, unknown>;
	};
	expect(native({ nativeCrashes: false })).toMatchObject({ key: '', crashes: false });
	expect(native({ nativeCrashes: false, replay: false })).toMatchObject({ key: '' });
	expect(native({ nativeCrashes: false, replay: record().replay })).toMatchObject({
		key: PUB,
		crashes: false
	});
	const usual = native({ replay: record().replay });
	expect(usual['key']).toBe(PUB);
	expect(usual).not.toHaveProperty('crashes');
});

test('in development, or without its native half, it is never called', () => {
	expect(open({ env: 'development' }).told).toEqual([]);
	const { replay, told } = record(false);
	new Phone().start({ replay, nativeCrashes: false }).captureError(new Error('x'));
	expect(told).toEqual([]);
});

test('a defect in it does not reach the app', () => {
	const { fita, phone } = open({
		replay: { isHere: true, start: boom, visit: boom, failed: boom, off: boom }
	});
	expect(fita.captureError(new Error('x'))).toEqual(expect.any(String));
	expect(phone.warnings.join()).toContain('the session recording failed');
});
