/**
 * URLs without React Native's `URL`, which is made of loose expressions (it accepts `http://a\@b` and does not
 * understand `[::1]`): here the reading is strict, and anything without the expected shape is rejected.
 */

import { startsUrl } from '../../shared/src/targets.ts';

// scheme://host[:port][/path][?query][#fragment], without user or password
const URL_PARTS =
	/^([a-zA-Z][a-zA-Z0-9+.-]*):\/\/(\[[0-9a-fA-F:.]+\]|[A-Za-z0-9.-]+)(?::(\d{1,5}))?(\/[^?#\s\\]*)?(\?[^#\s]*)?(#\S*)?$/;

const LOCAL = new Set(['localhost', '127.0.0.1', '[::1]']);

type Parts = {
	scheme: string;
	host: string;
	port: string;
	path: string;
	query: string;
	hash: string;
};

function parts(raw: string): Parts | null {
	const m = URL_PARTS.exec(raw.trim());
	if (!m) return null;
	return {
		scheme: m[1]!.toLowerCase(),
		host: m[2]!.toLowerCase(),
		port: m[3] ?? '',
		path: m[4] ?? '',
		query: m[5] ?? '',
		hash: m[6] ?? ''
	};
}

/** The ingest host, without a trailing slash, or `null` if it is not safe (HTTP only for this machine). */
export function safeHost(raw: unknown): string | null {
	if (typeof raw !== 'string') return null;
	const p = parts(raw);
	if (!p || p.query || p.hash) return null;
	if (p.scheme !== 'https' && !(p.scheme === 'http' && LOCAL.has(p.host))) return null;
	if (p.port && (Number(p.port) < 1 || Number(p.port) > 65535)) return null;
	const port = p.port && !(p.scheme === 'https' && p.port === '443') ? `:${p.port}` : '';
	return `${p.scheme}://${p.host}${port}${p.path}`.replace(/\/+$/, '');
}

/**
 * Does the request go to one of the `traceparent` targets? A text without `://` is a host, and includes its
 * subdomains (`api.example.com`); with `://`, the start of the URL, up to where a part of it ends; a regular expression, the whole URL.
 */
export function targetMatches(url: string, targets: readonly (string | RegExp)[]): boolean {
	const p = parts(url);
	for (const target of targets) {
		if (target instanceof RegExp) {
			target.lastIndex = 0;
			try {
				if (target.test(url)) return true;
			} catch {
				// carry on
			}
		} else if (typeof target === 'string' && target !== '') {
			if (target.includes('://')) {
				if (startsUrl(url, target)) return true;
			} else if (p) {
				const host = target.toLowerCase();
				if (p.host === host || p.host.endsWith(`.${host}`)) return true;
			}
		}
	}
	return false;
}
