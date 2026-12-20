/** Sending through the system's HTTP stack (the native module's `send`), with the answer as the queue understands it. */

import {
	refusalCode,
	resultOf,
	type SendResult,
	type Transport
} from '../../shared/src/transport.ts';
import { parseObject, type NativeFita, type NativeResponse } from './native.ts';

/** How much of the answer is read: only the reason for the rejection matters. */
const MAX_ANSWER_BYTES = 4096;

/** The native side's answer as the queue understands it: it worked, retry or give up. */
export function sendResult(r: NativeResponse): SendResult {
	const status = typeof r.status === 'number' ? r.status : 0;
	const result = resultOf(status, r.retryAfter);
	return result.ok || result.retry || result.code === 'redirect'
		? result
		: { ...result, code: refusalCode(status, r.body) };
}

export function nativeTransport(native: NativeFita): Transport {
	return async ({ url, headers, body }) => {
		let raw: unknown;
		try {
			raw = await native.send(url, JSON.stringify(headers), body, MAX_ANSWER_BYTES);
		} catch {
			return { ok: false, retry: true };
		}
		return sendResult(parseObject<NativeResponse>(raw, { status: 0 }));
	};
}
