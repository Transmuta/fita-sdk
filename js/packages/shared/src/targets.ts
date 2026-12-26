/**
 * Which addresses the `traceparent` goes to in a server's outgoing calls (`tracePropagationTargets`). None by default:
 * the trace's id doesn't leak to another company's service. The call becomes a span all the same.
 *
 * Each target is an exact host (`api.example.com`, or with its port, `localhost:3001`), the subdomains of one
 * (`*.example.com`), the beginning of a URL (`https://api.example.com/v2`, which matches `/v2/orders`, but not `/v2x`
 * or `api.example.com.other.site`), a regular expression over the whole URL, or `*`, every address.
 */

import { attempt } from './safe.ts';

export type Target = string | RegExp;

/** The option (a list) or the environment variable (separated by commas), without what isn't a target. */
export function readTargets(input: unknown, warn: (message: string) => void): Target[] {
	if (input === undefined || input === null) return [];
	const list: unknown[] | undefined =
		typeof input === 'string' ? input.split(',') : Array.isArray(input) ? input : undefined;
	const out: Target[] = [];
	for (const target of list ?? [undefined]) {
		if (target instanceof RegExp) out.push(target);
		else if (typeof target === 'string') {
			if (target.trim()) out.push(target.trim().toLowerCase());
		} else
			warn(
				'tracePropagationTargets must be a list of hosts, *.domain, beginnings of a URL or regular expressions: what is not one was left out.'
			);
	}
	return out;
}

/** Does the URL begin with `target`, ending where a part of it ends? `https://a.com` is not `https://a.com.other`. */
export function startsUrl(url: string, target: string): boolean {
	const start = target.toLowerCase();
	const lower = url.toLowerCase();
	if (!start || !lower.startsWith(start)) return false;
	const next = lower[start.length];
	return next === undefined || start.endsWith('/') || '/?#'.includes(next);
}

function matches(target: Target, url: string, host: string, hostname: string): boolean {
	if (target instanceof RegExp) {
		// with the `g` flag, the expression remembers where it stopped, and would alternate between yes and no
		target.lastIndex = 0;
		return target.test(url);
	}
	if (target === '*') return true;
	if (target.includes('://')) return startsUrl(url, target);
	if (target.startsWith('*.')) return hostname.endsWith(target.slice(1));
	return target === hostname || target === host;
}

/** Does the `traceparent` go to this URL? */
export function isTarget(url: unknown, targets: readonly Target[]): boolean {
	if (typeof url !== 'string' || targets.length === 0) return false;
	const parsed = attempt(() => new URL(url), undefined);
	if (!parsed) return false;
	return targets.some((t) => attempt(() => matches(t, url, parsed.host, parsed.hostname), false));
}
