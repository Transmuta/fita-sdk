/**
 * URLs without React Native's `URL`, which is made of loose expressions (it accepts `http://a\@b` and does not
 * understand `[::1]`): here the reading is strict, and anything without the expected shape is rejected.
 */

import { startsUrl } from '../../shared/src/targets.ts';
import { cut } from '../../shared/src/text.ts';
import { cleanPath } from '../../shared/src/trail.ts';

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

// http(s)://[user[:password]@]host[:port][/path], up to the query or the fragment
const HTTP_URL =
	/^(https?):\/\/(?:[^/?#\\]*@)?(\[[0-9a-f:.]+\]|[^\s/?#@:\\[\]]+)(?::(\d{0,5}))?(\/[^?#]*)?(?:[?#]|$)/i;
const DEFAULT_PORTS: Record<string, string> = { http: '80', https: '443' };
const MAX_ADDRESS = 1000;

/**
 * The address of a call as a span carries it (`urls` in contract/device_spans.json): without the query, the fragment
 * and the user and password, and with the path clean. `undefined` for what is not HTTP or cannot be read.
 */
export function cleanAddress(raw: string): { url: string; path: string } | undefined {
	const m = HTTP_URL.exec(raw.trim());
	if (!m) return undefined;
	const scheme = m[1]!.toLowerCase();
	const host = m[2]!.toLowerCase();
	const port = m[3] && m[3] !== DEFAULT_PORTS[scheme] ? `:${m[3]}` : '';
	const path = cleanPath(host, (m[4] ?? '/').replace(/\\/g, '/').replace(/\s/g, '%20'));
	return {
		url: cut(`${scheme}://${host}${port}${path}`, MAX_ADDRESS),
		path: cut(path, MAX_ADDRESS)
	};
}

const MAX_SCREEN = 300;
const UUID = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;

/** A long piece with letters and digits mixed: a token, a key or an id. */
const isMixed = (text: string) => text.length >= 16 && /[0-9]/.test(text) && /[A-Za-z]/.test(text);

/** Did this piece of a screen's name come filled in? A template's parameter (`:id`) starts with a colon. */
const isFilled = (piece: string) =>
	/^[0-9][0-9 .\-_+()]*$/.test(piece) ||
	/@|%40|%3a|.:/i.test(piece) ||
	UUID.test(piece) ||
	piece.split(/[-_.]/).some(isMixed);

/**
 * The template of a screen's name (`screens` in contract/device_spans.json): `/order/:id`, also when the app gave
 * `/order/8123`. Empty without a name.
 */
export function screenTemplate(name: string | undefined): string {
	const path = (name ?? '').split(/[?#]/, 1)[0]!.trim();
	if (!path) return '';
	const pieces = `/${path.replace(/^\/+/, '')}`.split('/');
	return cut(pieces.map((piece) => (isFilled(piece) ? ':id' : piece)).join('/'), MAX_SCREEN);
}
