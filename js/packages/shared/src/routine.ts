/**
 * The routine nobody is behind (contract/routine.json): the orchestrator's health probe and the scrape of the metrics
 * endpoint. Kubernetes calls the probe every few seconds in every pod, and each call became a trace that spent the
 * plan's quota and filled the search with lines nobody opens. A request to one of these paths becomes neither a trace
 * nor a point of `http.server.request.duration`.
 */

export const DEFAULT_IGNORED_PATHS: readonly string[] = [
	'/health',
	'/healthz',
	'/ready',
	'/readyz',
	'/livez',
	'/metrics'
];

/** A path of the app's list, with the leading slash and without the trailing one. */
function normalize(path: string): string {
	const withSlash = path.startsWith('/') ? path : `/${path}`;
	return withSlash.length > 1 ? withSlash.replace(/\/+$/, '') || '/' : withSlash;
}

/** The app's list, from `FITA_IGNORE_PATHS`: separated by commas, empty pieces dropped. */
export const readPathList = (value: string | undefined): string[] =>
	(value ?? '')
		.split(',')
		.map((piece) => piece.trim())
		.filter((piece) => piece !== '');

/** The list in force: the default one plus the app's, or none when the app keeps the routine (`traceRoutine`). */
export function ignoredPaths(extra: readonly unknown[], keepRoutine: boolean): string[] {
	if (keepRoutine) return [];
	const own = extra.filter((p): p is string => typeof p === 'string' && p.trim() !== '');
	return [...new Set([...DEFAULT_IGNORED_PATHS, ...own.map((p) => normalize(p.trim()))])];
}

/**
 * The path as the server routes it: `.` and `..` resolved (escaped too) and the %-escapes decoded. Without it,
 * `/healthz/../admin` would pass for the probe, and the request to /admin would go untraced.
 */
function routed(path: string): string {
	let resolved: string;
	try {
		resolved = new URL(path, 'http://x').pathname;
	} catch {
		return path;
	}
	try {
		return decodeURIComponent(resolved);
	} catch {
		return resolved;
	}
}

/** Whether the request's path is in the list: equal to one of them, or under one of them. */
export function isIgnoredPath(path: unknown, list: readonly string[]): boolean {
	if (typeof path !== 'string' || list.length === 0) return false;
	const query = path.search(/[?#]/);
	const bare = normalize(routed(query === -1 ? path : path.slice(0, query)));
	return list.some((ignored) => bare === ignored || bare.startsWith(`${ignored}/`));
}

// ----- The static files (contract/static-assets.json) -----
//
// A page with 30 scripts made 30 traces named only "GET", with no route, and 30 points of the request duration: what
// @sentry/node's `ignoreStaticAssets` leaves out (on by default), plus the folders where SvelteKit, Next and Nuxt
// serve their build, whose source maps and JSON manifests Sentry's extensions miss.

const STATIC_EXTENSION = /\.(ico|png|jpg|jpeg|gif|svg|css|js|woff|woff2|ttf|eot|webp|avif)$/;
const METADATA = /^\/(robots\.txt|sitemap\.xml|manifest\.json|browserconfig\.xml)$/;
const BUILD_FOLDERS = ['/_app/immutable/', '/_next/static/', '/_nuxt/'];
// SvelteKit's version, which the page asks for to know a new deploy is out
const BUILD_FILES = ['/_app/version.json'];

/** Whether the request is a GET to a static file or to a framework's build. Never throws. */
export function isStaticAsset(method: unknown, path: unknown): boolean {
	if (typeof method !== 'string' || method.toUpperCase() !== 'GET' || typeof path !== 'string')
		return false;
	const end = path.search(/[?#]/);
	const bare = end === -1 ? path : path.slice(0, end);
	return (
		STATIC_EXTENSION.test(bare) ||
		METADATA.test(bare) ||
		BUILD_FILES.includes(bare) ||
		BUILD_FOLDERS.some((folder) => bare.startsWith(folder))
	);
}

const YES = new Set(['true', '1', 'on', 'yes']);
const NO = new Set(['false', '0', 'off', 'no']);

/** `FITA_IGNORE_STATIC_ASSETS`: `true` or `false`, or `undefined` when the code decides. */
export function readStaticSwitch(value: string | undefined): boolean | undefined {
	const raw = value?.trim().toLowerCase();
	if (raw !== undefined && YES.has(raw)) return true;
	if (raw !== undefined && NO.has(raw)) return false;
	return undefined;
}
