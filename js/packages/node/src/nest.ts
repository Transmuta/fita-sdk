/**
 * `@fita-sh/node/nest`: an error Nest answers with 500 becomes an error in Fita, only once.
 *
 *   import { APP_FILTER } from '@nestjs/core'
 *   import { FitaExceptionFilter } from '@fita-sh/node/nest'
 *
 *   @Module({ providers: [{ provide: APP_FILTER, useClass: FitaExceptionFilter }] })
 *
 * or `app.useGlobalFilters(new FitaExceptionFilter(app.get(HttpAdapterHost).httpAdapter))`.
 *
 * It is Nest's own exception filter (`BaseExceptionFilter`), with one step before it: it sends errors with status
 * 500 or above. The response and the error log are still Nest's. An app that already has its own global filter
 * calls `fita.captureError` there.
 *
 * This is the only module of the SDK that imports the library: Nest's filter is a class of its own, and Fita's
 * filter extends it. It only loads when the app imports `@fita-sh/node/nest`, and Nest belongs to the app (an
 * optional peer dependency).
 */

import * as nestCommon from '@nestjs/common';
import * as nestCore from '@nestjs/core';

import { fita } from './index.ts';
import { captureServerError, statusOf } from './records.ts';
import { routeOfRequest } from './requests.ts';

// Nest up to 11 is CommonJS, and 12 is ESM: what Node puts in `default` in the first case
type Core = typeof nestCore;
type Common = typeof nestCommon;
const core: Core = (nestCore as unknown as { default?: Core }).default ?? nestCore;
const common: Common = (nestCommon as unknown as { default?: Common }).default ?? nestCommon;

type Host = { getArgByIndex(index: number): unknown };

function statusOfNest(exception: unknown): number {
	const e = exception as { getStatus?: unknown } | null;
	if (e && typeof e.getStatus === 'function') {
		try {
			const status: unknown = (e.getStatus as () => unknown).call(e);
			if (typeof status === 'number') return status;
		} catch {
			// go on to the error's status
		}
	}
	return statusOf(exception);
}

/** The Nest exception filter that sends the 500 to Fita and answers as Nest would. */
export class FitaExceptionFilter extends core.BaseExceptionFilter {
	override catch(exception: unknown, host: Host): void {
		try {
			const req = host.getArgByIndex(0) as {
				method?: unknown;
				originalUrl?: unknown;
				url?: unknown;
			} | null;
			// the route's template (Nest on Express), never the address
			captureServerError(fita, exception, statusOfNest(exception), 'nestjs', {
				method: req?.method,
				path: routeOfRequest(req)
			});
		} catch {
			// the integration never takes the app down
		}
		super.catch(exception, host as Parameters<nestCore.BaseExceptionFilter['catch']>[1]);
	}
}

// Nest's `@Catch()`, without the decorator syntax: catches every exception
common.Catch()(FitaExceptionFilter);
