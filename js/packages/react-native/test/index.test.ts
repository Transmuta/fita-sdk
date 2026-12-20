// The package as the app imports it: the native module and `AppState` come from its `react-native`.
import { expect, test, vi } from 'vitest';

import { Phone, PUB, settled } from './helpers.ts';

const phone = new Phone();
const listeners: ((state: string) => void)[] = [];
vi.mock('react-native', () => ({
	TurboModuleRegistry: {
		get: (name: string) => (name === 'FitaReactNative' ? phone.native : null)
	},
	AppState: {
		currentState: 'active',
		addEventListener: (_type: string, listener: (state: string) => void) => {
			listeners.push(listener);
			return { remove: () => void listeners.pop() };
		}
	}
}));

test("the package's fita talks to the app's module, and hears the app go to the background", async () => {
	const { default: standard, fita } = await import('../src/index.ts');
	expect(standard).toBe(fita);
	fita.init({ key: PUB, captureUncaught: false, console: false });
	phone.answer = () => ({ status: 0 });
	fita.info('stored');
	for (const listener of listeners) listener('background');
	expect(phone.disk.get('queue-logs')).toContain('stored');
	await settled();
	phone.answer = () => ({ status: 202 });
	expect(await fita.close(500)).toBe(true);
	expect(listeners).toEqual([]);
	// the client's state does not show to whoever writes it to the console
	expect(JSON.stringify(fita)).toBe('{}');
	expect(Object.values(fita).every((value) => typeof value === 'function')).toBe(true);
});
