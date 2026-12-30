/**
 * The error event: the exception with its chain of causes, who the user was, the flags, the screen and the device. Each
 * error is sent only once, whether it comes from `captureError` or went unhandled.
 */

import {
	createSentErrors,
	envelope,
	exceptionValues,
	type ExceptionValue
} from '../../shared/src/errors.ts';
import { isIgnored } from '../../shared/src/ignore.ts';
import { readFields } from '../../shared/src/safe.ts';
import type { Config } from './config.ts';
import type { Device } from './device.ts';
import type { Flags } from './flags.ts';
import type { DeviceInfo } from './native.ts';
import type { Outbox } from './outbox.ts';
import type { Fields } from './types.ts';
import { VERSION } from './version.ts';
import type { Visit } from './visit.ts';

const SDK = { name: 'fita-sh.react-native', version: VERSION };

/** How the error arrived: who caught it, and whether the app handled it. */
export type Mechanism = { type: string; handled: boolean };
/** Sends the error and returns the event's id; an error already sent returns its earlier id, and one the app ignores, none. */
export type Capture = (error: unknown, mechanism: Mechanism, fields?: Fields) => string | undefined;

/**
 * Hermes writes `function (address at file:line:column)`: the file goes without the `address at`.
 * `InternalBytecode.js` is Hermes's own code (the promises), which is not the app's and has no map.
 */
function cleanFrames(values: ExceptionValue[]): ExceptionValue[] {
	for (const { stacktrace } of values)
		for (const frame of stacktrace?.frames ?? []) {
			frame.filename = frame.filename.replace(/^address at /, '');
			if (frame.abs_path) frame.abs_path = frame.abs_path.replace(/^address at /, '');
			if (frame.filename === 'InternalBytecode.js') frame.in_app = false;
		}
	return values;
}

/** `Type: message` and `file:line` of the app's own frame closest to the error. The app's `beforeSend` may have changed anything. */
function summary(clean: Record<string, unknown>): [message: string, where: string] {
	const { values } = (clean['exception'] ?? {}) as { values?: Partial<ExceptionValue>[] };
	const last = Array.isArray(values) ? values[values.length - 1] : undefined;
	const { type = '', value = '', stacktrace } = last ?? {};
	const own = stacktrace?.frames?.filter((each) => each.in_app).pop();
	// a bundle has everything in its first line: there, the column is what tells one place from another
	const column = own?.lineno === 1 && own.colno ? `:${own.colno}` : '';
	// on iOS, the whole path of the app on the device comes with it
	const file = String(own?.filename).replace(/^.*\//, '');
	const where = own ? `${file}${own.lineno ? `:${own.lineno}` : ''}${column}` : '';
	return [value ? `${type}: ${value}` : type, where];
}

export function createCapture(
	c: Config,
	visit: Visit,
	flags: Flags,
	device: Device,
	info: DeviceInfo,
	outbox: Outbox,
	/** An error is on its way, already without what never leaves the app. */
	onSent: (message: string, where: string) => void
): Capture {
	const sent = createSentErrors();
	return (error, mechanism, fields) => {
		const before = sent.idOf(error);
		if (before) return before;
		const id = device.hex(32);
		const values = cleanFrames(exceptionValues(error, c.policy));
		const last = values[values.length - 1];
		if (isIgnored(c.ignoreErrors, last?.type ?? '', last?.value ?? '')) return undefined;
		sent.remember(error, id);
		if (last) Object.assign(last, { mechanism });
		const data = {
			event_id: id,
			timestamp: Date.now() / 1000,
			platform: 'javascript',
			level: 'error',
			environment: c.env,
			exception: { values },
			tags: {
				service: c.service,
				...flags.seen(),
				...(visit.screen ? { screen: visit.screen } : {})
			},
			extra: fields && typeof fields === 'object' ? readFields(fields) : {},
			contexts: info.contexts && typeof info.contexts === 'object' ? info.contexts : {},
			sdk: SDK,
			...(c.release ? { release: c.release } : {}),
			...(visit.person ? { user: { id: visit.person.id } } : {})
		};
		outbox.put({ type: 'error', data }, 3, (clean) => {
			onSent(...summary(clean));
			return envelope({ ...clean, event_id: id }, SDK);
		});
		return id;
	};
}
