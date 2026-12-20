/**
 * The end of the process: the error nobody handled, the script that finished and the signal to stop. In all of them,
 * the SDK sends what is left with a short deadline, and the process ends as it would without it: the same exit code,
 * the same signal, and the app deciding when it handles them.
 */

import { inspect } from 'node:util';

import { attempt, isObject, messageOf } from '../../shared/src/safe.ts';

/** How long the SDK holds a process that is ending, all told. */
const EXIT_MS = 2000;
/** The guarantee of the exit: a little after the deadline, in case even that fails. */
const FORCE_MS = 2500;

/** Node's mode for an unhandled promise rejection (`--unhandled-rejections`). */
function rejectionMode(): string {
	const args = [...process.execArgv, ...(process.env['NODE_OPTIONS'] ?? '').split(/\s+/)];
	let mode = 'throw';
	for (const [i, arg] of args.entries()) {
		if (arg.startsWith('--unhandled-rejections=')) mode = arg.slice(arg.indexOf('=') + 1);
		else if (arg === '--unhandled-rejections') mode = args[i + 1] || mode;
	}
	return mode;
}

/**
 * What Node takes to the exit: the error itself, or the one it creates for a promise rejected with something else.
 */
function rejectionError(reason: unknown): object {
	const isErrorLike = () =>
		reason instanceof Error || (isObject(reason) && Object.hasOwn(reason, 'stack'));
	if (attempt(isErrorLike, false)) return reason as object;
	const error = new Error(
		'This error originated either by throwing inside of an async function without a catch block, ' +
			'or by rejecting a promise which was not handled with .catch(). The promise rejected with the reason ' +
			`"${attempt(() => inspect(reason), '')}".`
	);
	error.name = 'UnhandledPromiseRejection';
	return Object.assign(error, { code: 'ERR_UNHANDLED_REJECTION' });
}

/** Listens to a process event. Returns how to stop. */
function listen(event: string, listener: (...args: unknown[]) => void): () => void {
	process.on(event, listener);
	return () => void process.removeListener(event, listener);
}

export type UncaughtHooks = {
	/** Sends the unhandled error. Never throws. */
	capture: (error: unknown, mechanism: string) => string | undefined;
	/** `error` already went in event `id`: if it comes back, it must not be sent again. */
	alias: (error: object, id: string) => void;
	/** Sends everything left, in a single attempt. */
	flush: (timeoutMs: number) => Promise<unknown>;
};

/** Starts seeing the errors nobody handles. Returns how to stop. */
export function watchUncaught({ capture, alias, flush }: UncaughtHooks): () => void {
	let crashing = false;

	// Nobody else handles it: do what Node would do (write it and exit with 1), after trying to send. Exit code 1
	// applies from here on, and a timer that holds the process guarantees the exit: when `uncaughtException` is
	// handled, Node considers the error resolved, and without this the process could end on its own, with 0, before
	// the send (the orchestrator would see success in an app that crashed).
	function crash(error: unknown): void {
		crashing = true;
		process.exitCode = 1;
		setTimeout(() => process.exit(1), FORCE_MS);
		try {
			process.stderr.write(`\n${inspect(error)}\n\nNode.js ${process.version}\n`);
		} catch {
			// go on to the exit
		}
		void flush(EXIT_MS).finally(() => process.exit(1));
	}

	const stopUncaught = listen('uncaughtException', (error, origin) => {
		if (crashing) process.exit(1);
		capture(
			error,
			origin === 'unhandledRejection' ? 'onunhandledrejection' : 'onuncaughtexception'
		);
		if (process.listenerCount('uncaughtException') <= 1) crash(error);
	});

	/**
	 * In the default mode, a rejected promise becomes `uncaughtException`: the app handles it, or it exits with 1.
	 */
	function raise(error: object): void {
		if (process.listenerCount('uncaughtException') <= 1) return crash(error);
		const emit = process.emit.bind(process) as (name: string, ...args: unknown[]) => boolean;
		emit('uncaughtExceptionMonitor', error, 'unhandledRejection');
		emit('uncaughtException', error, 'unhandledRejection');
	}

	// The unhandled promise rejection. With an `unhandledRejection` listener, Node no longer takes the process down;
	// so when the SDK's is the only one, it does what Node would do with no listener at all in the mode it runs in
	// (`--unhandled-rejections`). With a listener from the app, the app decides, as it would without the SDK. In
	// `strict`, Node has already passed it through `uncaughtException`.
	const mode = rejectionMode();
	const stopRejection = listen('unhandledRejection', (reason) => {
		if (mode === 'strict') return;
		const error = rejectionError(reason);
		const id = capture(reason, 'onunhandledrejection');
		if (id && error !== reason) alias(error, id);
		if (process.listenerCount('unhandledRejection') > 1) return;
		if (mode === 'throw') raise(error);
		else if (mode === 'warn-with-error-code') {
			process.exitCode = 1;
			try {
				process.emitWarning(messageOf(error), 'UnhandledPromiseRejectionWarning');
			} catch {
				// carry on
			}
		}
	});

	return () => {
		stopUncaught();
		stopRejection();
	};
}

export type ExitHooks = {
	/** How much hasn't gone out yet. */
	pending: () => number;
	/** Fita is out of reach: waiting for it would only delay the exit. */
	unreachable: () => boolean;
	/** Gives up on what is in flight. */
	giveUp: () => void;
	/** Sends everything left (`hold` and `once` are those of `Lane.flush`). */
	flush: (timeoutMs: number, how?: { hold?: boolean; once?: boolean }) => Promise<unknown>;
};

/** Sends what is left when the script ends or the process gets `SIGTERM` or `SIGINT`. Returns how to stop. */
export function watchExit({ pending, unreachable, giveUp, flush }: ExitHooks): () => void {
	let exiting = false;
	const stopBeforeExit = listen('beforeExit', () => {
		if (exiting || pending() === 0) return;
		exiting = true;
		if (unreachable()) return giveUp();
		// nothing in the SDK holds the process, and this wait is what keeps it alive until then
		void flush(EXIT_MS, { hold: true, once: true }).finally(() => {
			// Fita didn't answer in time: a single attempt (`exiting` stays), otherwise `beforeExit` would keep
			// coming back forever
			if (pending() === 0) exiting = false;
			else giveUp();
		});
	});

	const stopSignals = (['SIGTERM', 'SIGINT'] as const).map((signal) => {
		const stop = listen(signal, () => {
			// With another listener, the app takes care of the exit: just send what is left.
			if (process.listenerCount(signal) > 1) {
				void flush(EXIT_MS);
				return;
			}
			// With no other listener, the signal is ours: hold the process until everything is sent and raise the
			// signal again, so it ends as it would without the SDK.
			stop();
			const hold = setTimeout(() => {}, FORCE_MS);
			void flush(EXIT_MS, { once: true }).finally(() => {
				clearTimeout(hold);
				process.kill(process.pid, signal);
			});
		});
		return stop;
	});

	return () => {
		stopBeforeExit();
		for (const stop of stopSignals) stop();
	};
}
