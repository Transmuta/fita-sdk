/**
 * `@fita-sh/browser/next`: the error an error boundary of Next's App Router caught (`app/error.tsx`,
 * `app/global-error.tsx`), as `@sentry/nextjs` documents with `captureException` in the boundary's effect.
 *
 *   // app/global-error.tsx (and app/error.tsx, app/orders/[id]/error.tsx…)
 *   'use client'
 *   import { useEffect } from 'react'
 *   import { fita } from '@fita-sh/browser'
 *   import { captureBoundaryError } from '@fita-sh/browser/next'
 *
 *   export default function GlobalError({ error }: { error: Error & { digest?: string } }) {
 *     useEffect(() => captureBoundaryError(fita, error, { route: '/orders/[id]' }), [error])
 *     …
 *   }
 *
 * React catches what breaks while rendering and hands it to the nearest boundary, so it never escapes to the page and
 * the browser SDK alone never sees it. Here it goes once, as unhandled. An error with a `digest` broke on the server
 * (a Server Component, a Server Action): the browser only gets a copy without its stack, and `onRequestError` of
 * `@fita-sh/node/next` already sent the real one, so it stays out. The route's template, when the boundary knows it,
 * goes in place of the page's address; without it, no address goes. Nothing here imports Next or React.
 */

import { attempt, isObject } from '../../shared/src/safe.ts';
import { internalOf } from './internal.ts';
import type { Fita } from './types.ts';

export type BoundaryOptions = {
	/** The route's template (`/orders/[id]`) the boundary is in, never the filled-in address. */
	route?: string | undefined;
};

/** Sends the error the boundary caught, unless the server already did. Never throws. */
export function captureBoundaryError(
	client: Fita,
	error: unknown,
	options: BoundaryOptions = {}
): void {
	attempt(() => {
		const digest = isObject(error) ? (error as { digest?: unknown }).digest : undefined;
		if (typeof digest === 'string' && digest) return;
		const route = options?.route;
		internalOf(client)?.capture(
			error,
			'nextjs',
			typeof route === 'string' && route ? route : undefined
		);
	}, undefined);
}
