/**
 * Unhandled JavaScript errors (through `ErrorUtils`, chained to the handler that was already there) and promises rejected
 * without a `catch` (through Hermes's tracker). The app closes as it would without the SDK, only with the error stored first.
 */

import { textOf } from '../../shared/src/redact.ts';
import { attempt, isError, UNREADABLE } from '../../shared/src/safe.ts';

type ErrorHandler = (error: unknown, isFatal?: boolean) => void;

/** What React Native and Hermes put on the global for this. */
export type ErrorGlobals = {
	ErrorUtils?: {
		getGlobalHandler?(): ErrorHandler;
		setGlobalHandler?(handler: ErrorHandler): void;
	};
	HermesInternal?: {
		enablePromiseRejectionTracker?(options: {
			allRejections: boolean;
			onUnhandled: (id: number, rejection: unknown) => void;
			onHandled: (id: number) => void;
		}): void;
	};
	__DEV__?: boolean;
};

/** How long an app about to crash waits for the request. */
const CRASH_WAIT_MS = 2000;

export type Uncaught = {
	/** Sends the error. `mechanism` says who caught it. It must not throw. */
	capture(error: unknown, mechanism: 'onerror' | 'onunhandledrejection'): void;
	/** Stores the queue on the device, right away. It must not throw. */
	save(): void;
	/** Sends the queue, for up to `timeoutMs`. */
	flush(timeoutMs: number): Promise<unknown>;
};

/** Catches unhandled errors. Returns how to undo it: a handler someone else set later stays. */
export function watchErrors(g: ErrorGlobals, sdk: Uncaught): () => void {
	const utils = g.ErrorUtils;
	if (!utils?.getGlobalHandler || !utils.setGlobalHandler) return () => {};
	const previous = utils.getGlobalHandler();
	let falling = false;

	const pass = (error: unknown, isFatal?: boolean) => {
		if (typeof previous === 'function') previous(error, isFatal);
	};
	const handler: ErrorHandler = (error, isFatal) => {
		if (falling) return pass(error, isFatal);
		sdk.capture(error, 'onerror');
		if (!isFatal) return pass(error, isFatal);
		falling = true;
		// on the device before any waiting: the app may not reach the end of it
		sdk.save();
		let passed = false;
		const finish = () => {
			if (passed) return;
			passed = true;
			clearTimeout(safety);
			sdk.save();
			pass(error, isFatal);
		};
		const safety = setTimeout(finish, CRASH_WAIT_MS + 500);
		sdk
			.flush(CRASH_WAIT_MS)
			.catch(() => {})
			.then(finish)
			// The previous handler may throw: that is how some of them bring the app down. Inside the promise, it would
			// become an unowned rejection, and the app would stay up, broken.
			.catch((thrown: unknown) => {
				setTimeout(() => {
					throw thrown;
				}, 0);
			});
	};
	utils.setGlobalHandler(handler);
	return () => {
		if (utils.getGlobalHandler?.() === handler) utils.setGlobalHandler?.(previous);
	};
}

/**
 * Catches promises rejected without a `catch`. Hermes has a single tracker, and React Native uses its own in
 * development to warn: `warn` (the `console.warn` from before the capture) shows the same warning.
 */
export function watchRejections(
	g: ErrorGlobals,
	sdk: Pick<Uncaught, 'capture'>,
	warn: (message: string) => void
): void {
	g.HermesInternal?.enablePromiseRejectionTracker?.({
		allRejections: true,
		onUnhandled(id, rejection) {
			sdk.capture(rejection, 'onunhandledrejection');
			if (!g.__DEV__) return;
			const text = isError(rejection)
				? attempt(() => `${rejection.message}\n${rejection.stack ?? ''}`, UNREADABLE)
				: textOf(rejection);
			attempt(() => warn(`Possible unhandled promise rejection (id: ${id}):\n${text}`), undefined);
		},
		onHandled() {}
	});
}
