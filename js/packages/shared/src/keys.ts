/**
 * The project key and the ingest host (https://fita.sh/docs/sdk, "Configuration").
 *
 * The key says the region and the kind: `fita_<region>_sec_…` (the secret one, server only) and
 * `fita_<region>_pub_…` (the public one, for browsers and phones). The public API's key (`fita_<region>_api_…`)
 * doesn't send data, and is rejected here so it doesn't end up in the wrong place.
 *
 * The address is the region's (`https://in-br.fita.sh`) or the configuration's `host`, which can only be HTTPS.
 * HTTP is valid only for the machine itself (`localhost`, `127.0.0.1`, `[::1]`), in development: the key goes in
 * every request, and must not cross the network unencrypted.
 */

export type KeyKind = 'secret' | 'public';
export type Key = { value: string; region: string; kind: KeyKind };

const KEY = /^fita_([a-z]{2})_(sec|pub)_[A-Za-z0-9_-]{8,200}$/;

/** The parsed key, or the reason it won't do. */
export function parseKey(raw: unknown): Key | { error: string } {
	if (typeof raw !== 'string' || raw.trim() === '') return { error: 'no key' };
	const value = raw.trim();
	if (/^fita_[a-z]{2}_api_/.test(value)) {
		return { error: "the public API's key does not send data: use the project's ingest key" };
	}
	const m = KEY.exec(value);
	if (!m) return { error: "the key is not in Fita's format (fita_br_sec_… or fita_br_pub_…)" };
	return { value, region: m[1]!, kind: m[2] === 'sec' ? 'secret' : 'public' };
}

const LOCAL = new Set(['localhost', '127.0.0.1', '[::1]']);

/** The ingest address, without a trailing slash, or `null` if it isn't safe. */
export function safeHost(raw: string): string | null {
	let url: URL;
	try {
		url = new URL(raw.trim());
	} catch {
		return null;
	}
	if (url.username || url.password || url.search || url.hash) return null;
	const local = LOCAL.has(url.hostname);
	if (url.protocol !== 'https:' && !(url.protocol === 'http:' && local)) return null;
	return `${url.origin}${url.pathname}`.replace(/\/+$/, '');
}

/** The address for the key's region. */
export function regionHost(region: string): string {
	return `https://in-${region}.fita.sh`;
}
