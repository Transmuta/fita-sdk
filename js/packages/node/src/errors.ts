/**
 * The error event: the exception with its chain of causes, who the user was, the flags and the span. Each error goes
 * out only once, whether it comes from the framework's handler, the unhandled one or `captureError`.
 */

import { hostname } from 'node:os';

import { withDebugIds } from '../../shared/src/debug-ids.ts';
import { errorDetails } from '../../shared/src/error-details.ts';
import { createSentErrors, envelope, eventId, exceptionValues } from '../../shared/src/errors.ts';
import { isIgnored } from '../../shared/src/ignore.ts';
import { isObject, readFields } from '../../shared/src/safe.ts';
import { cut } from '../../shared/src/text.ts';
import { traced } from './bridge.ts';
import type { Config } from './config.ts';
import type { ErrorRequest } from './internal.ts';
import type { Outbox } from './outbox.ts';
import type { Scopes } from './scope.ts';
import type { Fields } from './types.ts';
import { VERSION } from './version.ts';

const SDK = { name: 'fita-sh.node', version: VERSION };

/** How the error arrived: who caught it, and whether the app handled it. */
export type Mechanism = { type: string; handled: boolean };

export type Errors = {
	/**
	 * Sends the error and returns the event id; an error already sent returns the earlier id, and one the app
	 * chose to ignore (`ignoreErrors`), `undefined`.
	 */
	capture(
		error: unknown,
		mechanism: Mechanism,
		fields?: Fields,
		request?: ErrorRequest
	): string | undefined;
	/** `error` is the same error as event `id`, wrapped: it must not be sent again. */
	alias(error: object, id: string): void;
};

/** The event's request, without the query: what the user typed in the address stays in the app. */
function requestOf(request: ErrorRequest | undefined): Record<string, string> | undefined {
	if (!request?.method && !request?.path) return undefined;
	const out: Record<string, string> = {};
	if (request.method) out['method'] = request.method.slice(0, 16);
	if (request.path) out['url'] = cut(request.path.split(/[?#]/)[0]!, 2000);
	return out;
}

/** The error's code and what else its driver says of it (`error.code`, `error.constraint`), as fields. */
const details = (error: unknown): Fields =>
	Object.fromEntries(
		Object.entries(errorDetails(error)).map(([name, value]) => [`error.${name}`, value])
	);

export function createErrors(c: Config, scopes: Scopes, outbox: Outbox): Errors {
	const captured = createSentErrors();

	function eventOf(
		id: string,
		error: unknown,
		mechanism: Mechanism,
		fields: Fields | undefined,
		request: ErrorRequest | undefined
	): Record<string, unknown> {
		const values = exceptionValues(error, c.policy);
		const last = values.at(-1);
		if (last) Object.assign(last, { mechanism });
		// the framework's error handler runs outside `withUser`: there, what was attached to the error is used. The
		// context is the one the error left, the closest to where it happened
		const kept = isObject(error) ? scopes.contextOf(error) : undefined;
		const scope = scopes.current() ?? kept?.scope;
		const context = kept?.context ?? scopes.context();
		const crumbs = c.breadcrumbs ? (context?.trail.values() ?? []) : [];
		const span = traced((t) => t.current()) ?? kept?.span;
		const user = scope?.user;
		const sent = requestOf(request);
		const flags = Object.entries(scope?.flags ?? {}).map(([name, variant]) => [
			`flag.${name}`,
			variant
		]);
		return {
			event_id: id,
			timestamp: Date.now() / 1000,
			platform: 'node',
			level: 'error',
			environment: c.env,
			server_name: hostname(),
			exception: { values },
			tags: { service: c.service, ...Object.fromEntries(flags) },
			extra: {
				...context?.fields,
				...details(error),
				...(fields && typeof fields === 'object' ? readFields(fields) : {})
			},
			contexts: {
				runtime: { name: 'node', version: process.version },
				os: { name: process.platform },
				...(span ? { trace: { trace_id: span.traceId, span_id: span.spanId } } : {})
			},
			sdk: SDK,
			...(crumbs.length ? { breadcrumbs: { values: crumbs } } : {}),
			...(c.release ? { release: c.release } : {}),
			...(sent ? { request: sent } : {}),
			...(user ? { user: { id: user.id, ...(user.email ? { email: user.email } : {}) } } : {})
		};
	}

	return {
		capture(error, mechanism, fields, request) {
			const before = captured.idOf(error);
			if (before) return before;
			const id = eventId();
			const data = eventOf(id, error, mechanism, fields, request);
			const seen = (data['exception'] as { values: { type?: string; value?: string }[] }).values.at(
				-1
			);
			if (isIgnored(c.ignoreErrors, seen?.type ?? '', seen?.value ?? '')) return undefined;
			captured.remember(error, id);
			traced((t) => t.onError(error));
			outbox.put({ type: 'error', data }, 3, (clean) =>
				envelope(withDebugIds({ ...clean, event_id: id }, c.policy), SDK)
			);
			return id;
		},
		alias: (error, id) => captured.remember(error, id)
	};
}
