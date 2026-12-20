// The hooks for the end of the process, with a fake process: what only happens under pressure (Fita silent, a second
// error while the first one is going out) and Node's modes. The end of a real process is in process.test.ts.
import { EventEmitter } from 'node:events';
import { afterEach, beforeEach, describe, expect, test, vi } from 'vitest';

import { watchExit, watchUncaught } from '../src/exit.ts';

/** The process listeners in this test: vitest's own must not count, nor receive the fake error. */
let events: EventEmitter;
let exit: ReturnType<typeof vi.fn>;
let kill: ReturnType<typeof vi.fn>;
let emitWarning: ReturnType<typeof vi.fn>;
let written: string[];

beforeEach(() => {
	vi.useFakeTimers();
	events = new EventEmitter();
	written = [];
	exit = vi.fn();
	kill = vi.fn();
	emitWarning = vi.fn();
	const fake = {
		on: (name: string, fn: () => void) => events.on(name, fn),
		removeListener: (name: string, fn: () => void) => events.removeListener(name, fn),
		listenerCount: (name: string) => events.listenerCount(name),
		emit: (name: string, ...args: unknown[]) => events.emit(name, ...args),
		stderr: { write: (text: string) => written.push(text) },
		execArgv: [] as string[],
		env: {},
		version: 'v0',
		pid: 1,
		exitCode: undefined,
		exit,
		kill,
		emitWarning
	};
	vi.stubGlobal('process', fake);
});
afterEach(() => {
	vi.unstubAllGlobals();
	vi.useRealTimers();
});

const uncaught = () => {
	const hooks = {
		capture: vi.fn<(error: unknown, mechanism: string) => string | undefined>(() => 'id'),
		alias: vi.fn(),
		flush: vi.fn(() => Promise.resolve(true))
	};
	return { ...hooks, stop: watchUncaught(hooks) };
};
const mode = (value: string) => process.execArgv.push('--unhandled-rejections', value);

describe('an error nobody handles', () => {
	test('sends, writes the error and exits with 1 after the send', async () => {
		const { capture, flush } = uncaught();
		const error = new Error('broke');
		events.emit('uncaughtException', error, 'uncaughtException');
		expect(capture).toHaveBeenCalledWith(error, 'onuncaughtexception');
		expect(flush).toHaveBeenCalledWith(2000);
		expect(written.join()).toContain('broke');
		expect(process.exitCode).toBe(1);
		expect(exit).not.toHaveBeenCalled();
		await vi.advanceTimersByTimeAsync(0);
		expect(exit).toHaveBeenCalledWith(1);
	});

	test('with the send stuck, exits anyway in 2.5 s', async () => {
		const { flush } = uncaught();
		flush.mockReturnValue(new Promise(() => {}));
		events.emit('uncaughtException', new Error('broke'));
		await vi.advanceTimersByTimeAsync(2400);
		expect(exit).not.toHaveBeenCalled();
		await vi.advanceTimersByTimeAsync(200);
		expect(exit).toHaveBeenCalledWith(1);
	});

	test('a second error while the first one is going out ends the process at once', () => {
		const { flush } = uncaught();
		flush.mockReturnValue(new Promise(() => {}));
		events.emit('uncaughtException', new Error('first'));
		events.emit('uncaughtException', new Error('second'));
		expect(exit).toHaveBeenCalledWith(1);
	});

	test('an error that cannot even be written still exits with 1', async () => {
		uncaught();
		const evil = {
			[Symbol.for('nodejs.util.inspect.custom')]() {
				throw new Error('unreadable');
			}
		};
		events.emit('uncaughtException', evil);
		await vi.advanceTimersByTimeAsync(0);
		expect(exit).toHaveBeenCalledWith(1);
	});

	test('with a listener from the app, only sends', () => {
		const { capture } = uncaught();
		events.on('uncaughtException', () => {});
		events.emit('uncaughtException', new Error('broke'), 'unhandledRejection');
		expect(capture).toHaveBeenCalledWith(expect.any(Error), 'onunhandledrejection');
		expect(written).toEqual([]);
	});

	test('stopping puts the process back as it was', () => {
		const { stop } = uncaught();
		stop();
		expect(events.eventNames()).toEqual([]);
	});
});

describe('an unhandled promise rejection', () => {
	test('with something that is not an error: the app gets the error Node would create, and it does not go twice', () => {
		const { capture, alias } = uncaught();
		const received: unknown[] = [];
		events.on('uncaughtException', (error, origin) => received.push(error, origin));
		events.emit('unhandledRejection', { code: 7 });
		expect(capture).toHaveBeenCalledWith({ code: 7 }, 'onunhandledrejection');
		const [wrapped, origin] = received;
		expect(origin).toBe('unhandledRejection');
		expect(wrapped).toMatchObject({
			name: 'UnhandledPromiseRejection',
			code: 'ERR_UNHANDLED_REJECTION',
			message: expect.stringContaining('{ code: 7 }') as unknown
		});
		expect(alias).toHaveBeenCalledWith(wrapped, 'id');
	});

	test('with something that cannot even be read: the process still ends as in Node', async () => {
		uncaught();
		const { proxy, revoke } = Proxy.revocable({}, {});
		revoke();
		events.emit('unhandledRejection', proxy);
		await vi.advanceTimersByTimeAsync(0);
		expect(exit).toHaveBeenCalledWith(1);
	});

	test('--unhandled-rejections warn-with-error-code: warns, and the exit code is 1', () => {
		mode('warn-with-error-code');
		uncaught();
		events.emit('unhandledRejection', new Error('rejected'));
		expect(emitWarning).toHaveBeenCalledWith('rejected', 'UnhandledPromiseRejectionWarning');
		expect(process.exitCode).toBe(1);
		expect(exit).not.toHaveBeenCalled();
	});

	test.each(['warn', 'none'])(
		'--unhandled-rejections %s: sends, and the process carries on',
		(value) => {
			mode(value);
			const { capture } = uncaught();
			events.emit('unhandledRejection', new Error('rejected'));
			expect(capture).toHaveBeenCalledTimes(1);
			expect(process.exitCode).toBeUndefined();
		}
	);

	test('strict: Node has already passed it through uncaughtException, and it does not go again here', () => {
		mode('strict');
		const { capture } = uncaught();
		events.emit('unhandledRejection', new Error('rejected'));
		expect(capture).not.toHaveBeenCalled();
	});
});

describe('the script that ends and the signal to stop', () => {
	const watch = (o: { pending?: number[]; unreachable?: boolean } = {}) => {
		const left = o.pending ?? [1, 0];
		const hooks = {
			pending: () => (left.length > 1 ? left.shift()! : left[0]!),
			unreachable: () => o.unreachable ?? false,
			giveUp: vi.fn(),
			flush: vi.fn(() => Promise.resolve(true))
		};
		return { ...hooks, stop: watchExit(hooks) };
	};

	test('with nothing in the queue, holds nothing', () => {
		const { flush } = watch({ pending: [0] });
		events.emit('beforeExit');
		expect(flush).not.toHaveBeenCalled();
	});

	test('sends what is left while holding the process; if Fita did not answer, gives up and does not try again', async () => {
		const { flush, giveUp } = watch({ pending: [1] });
		events.emit('beforeExit');
		expect(flush).toHaveBeenCalledWith(2000, { hold: true, once: true });
		await vi.advanceTimersByTimeAsync(0);
		expect(giveUp).toHaveBeenCalledTimes(1);
		events.emit('beforeExit');
		expect(flush).toHaveBeenCalledTimes(1);
	});

	test('what the app left after the send goes too', async () => {
		const { flush } = watch({ pending: [1, 0, 1] });
		events.emit('beforeExit');
		await vi.advanceTimersByTimeAsync(0);
		events.emit('beforeExit');
		expect(flush).toHaveBeenCalledTimes(2);
	});

	test('with Fita out of reach, waits for nothing', () => {
		const { flush, giveUp } = watch({ unreachable: true });
		events.emit('beforeExit');
		expect(giveUp).toHaveBeenCalledTimes(1);
		expect(flush).not.toHaveBeenCalled();
	});

	test('a signal with no listener from the app: sends and raises it again, so the process ends because of it', async () => {
		const { flush } = watch();
		events.emit('SIGTERM');
		expect(flush).toHaveBeenCalledWith(2000, { once: true });
		expect(kill).not.toHaveBeenCalled();
		await vi.advanceTimersByTimeAsync(0);
		expect(kill).toHaveBeenCalledWith(1, 'SIGTERM');
		// without the SDK's listener, the signal raised again ends the process
		expect(events.listenerCount('SIGTERM')).toBe(0);
	});

	test('with a listener from the app, only sends: the app is what ends the process', async () => {
		const { flush, stop } = watch();
		events.on('SIGINT', () => {});
		events.emit('SIGINT');
		expect(flush).toHaveBeenCalledWith(2000);
		await vi.advanceTimersByTimeAsync(0);
		expect(kill).not.toHaveBeenCalled();
		stop();
		expect(events.eventNames()).toEqual(['SIGINT']);
	});
});
