// The package as the app uses it: what `replay()` gives to `fita.init`, with the native module on the other side.
import { afterEach, beforeEach, expect, test, vi } from 'vitest';

import type { Replay as Expected } from '../../react-native/src/types.ts';
import { Phone, settled } from '../../react-native/test/helpers.ts';

let told: unknown[][] = [];
let os = 'android';
let native: object | null = null;
const module = {
	start: (...a: unknown[]) => told.push(['start', ...a]),
	visit: (...a: unknown[]) => told.push(['visit', ...a]),
	failed: (...a: unknown[]) => told.push(['failed', ...a]),
	off: () => told.push(['off'])
};
vi.mock('react-native', () => ({
	TurboModuleRegistry: { get: () => native },
	Platform: {
		get OS() {
			return os;
		}
	}
}));

async function load(): Promise<(typeof import('../src/index.ts'))['replay']> {
	vi.resetModules();
	return (await import('../src/index.ts')).replay;
}

beforeEach(() => {
	told = [];
	os = 'android';
	native = module;
});
afterEach(() => vi.restoreAllMocks());

test('everything reaches the native side, in the order the SDK says it', async () => {
	const replay = await load();
	const phone = new Phone();
	const recording: Expected = replay({ ignoreScreens: ['/pin', '/account/*'] });
	const fita = phone.start({ replay: recording });
	const [visit, start] = told;
	expect(visit).toEqual(['visit', expect.any(String), expect.any(String), expect.any(Number)]);
	expect(start).toEqual(['start', ['/pin', '/account/*']]);
	fita.captureError(new TypeError('cart is empty'));
	await settled();
	expect(told[2]).toEqual([
		'failed',
		'TypeError: cart is empty',
		expect.stringMatching(/index\.test\.ts:\d+$/)
	]);
	fita.consent(false);
	expect(told[3]).toEqual(['visit', '', '', 0]);
	void fita.close(0);
	expect(told[4]).toEqual(['off']);
});

test('without the native half it does nothing, and says so only where it should have it', async () => {
	native = null;
	const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
	let recording = (await load())();
	expect(recording.isHere).toBe(false);
	expect(warn).toHaveBeenCalledOnce();
	recording.start();
	recording.visit(null);
	recording.failed('a', 'b');
	recording.off();
	expect(told).toEqual([]);
	os = 'ios';
	(await load())();
	expect(warn).toHaveBeenCalledTimes(2);
	os = 'web';
	recording = (await load())();
	expect(recording.isHere).toBe(false);
	expect(warn).toHaveBeenCalledTimes(2);
});

test('names that are not a text are left out', async () => {
	const replay = await load();
	replay({ ignoreScreens: ['/pin', 7, null] as string[] }).start();
	replay({ ignoreScreens: '/pin' as unknown as string[] }).start();
	expect(told).toEqual([
		['start', ['/pin']],
		['start', []]
	]);
});
