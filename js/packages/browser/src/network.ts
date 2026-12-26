/**
 * The site's requests: the `traceparent` goes on the ones to the site itself (and to the configured targets), and only
 * on those; and, with breadcrumbs on, each request becomes a step of the trail, with the method, the clean URL and the
 * status. The SDK's own are left out. Whatever carries the `traceparent` also becomes a trace, when traces are on in
 * Fita (`traces.ts`).
 */

import { watchCalls } from '../../shared/src/calls.ts';
import type { Guard } from '../../shared/src/guard.ts';
import { attempt } from '../../shared/src/safe.ts';
import { startsUrl } from '../../shared/src/targets.ts';
import type { Config } from './config.ts';
import { cleanUrl, type Trail } from './crumbs.ts';
import type { Tracer } from './traces.ts';

/** Does the `traceparent` go to `href`? Sent to another site, it would break the CORS there and give away the trace id. */
function allowed(href: string, targets: Config['targets']): boolean {
	if (new URL(href).origin === location.origin) return true;
	return targets.some((target) => {
		if (typeof target === 'string') return startsUrl(href, target);
		// with the `g` flag, the expression remembers where it stopped, and would alternate between yes and no
		target.lastIndex = 0;
		return target.test(href);
	});
}

/** Starts watching the requests. Returns how to undo it. */
export function watchNetwork(c: Config, tracer: Tracer, trail: Trail, guard: Guard): () => void {
	return watchCalls(window, ({ kind, method, url }, leads) => {
		const href = attempt(() => new URL(url, location.href).href, '');
		// the SDK's own
		if (href.startsWith(c.host)) return undefined;
		const traced =
			href && attempt(() => allowed(href, c.targets), false) && !leads()
				? tracer.request(method, url)
				: undefined;
		if (!traced && !c.crumbs) return undefined;
		return {
			traceparent: traced?.traceparent,
			end: (status, failure) =>
				guard.run('crumb', undefined, () => {
					if (c.crumbs)
						trail.add({
							category: kind,
							type: 'http',
							level: status === 0 || status >= 500 ? 'error' : status >= 400 ? 'warning' : 'info',
							data: { method, url: cleanUrl(url), status_code: status }
						});
					traced?.end(status, failure);
				})
		};
	});
}
