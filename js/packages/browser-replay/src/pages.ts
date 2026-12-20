/**
 * Where to record (`contract/browser.json`, `replay_pages`): the pages session replay never records (`ignorePages`)
 * and, when the list is not empty, the only ones it records (`pages`). A path is compared without the query string,
 * and `*` stands for any stretch, slashes included: `/account/*` matches `/account/orders/12`, not `/account`.
 *
 * "Never record" wins over everything, the visit with an error included, and Fita's list adds up with the code's.
 * The list of pages to record chosen in Fita wins over the code's; empty there, the code's applies. Fita applies the
 * same rule at the door, so a site with an older SDK stops storing those pages too.
 */

/** Up to how many paths each list carries, and how long each one can be. */
const MAX_PATHS = 20;
const MAX_LENGTH = 200;

export type Pages = { pages: string[]; ignorePages: string[] };

/** Does `path` fit `pattern` (with `*`, any stretch; without it, the same path)? */
export function matches(pattern: string, path: string): boolean {
	if (!pattern.includes('*')) return pattern === path;
	const parts = pattern.split('*').map((part) => part.replace(/[.+?^${}()|[\]\\]/g, '\\$&'));
	return new RegExp(`^${parts.join('.*')}$`, 's').test(path);
}

/** Is the page at `path` recorded? */
export function recorded(path: string, { pages, ignorePages }: Pages): boolean {
	if (ignorePages.some((pattern) => matches(pattern, path))) return false;
	return pages.length === 0 || pages.some((pattern) => matches(pattern, path));
}

/** A list of paths, read with care: what is not a path of a page is left out. */
export function pathList(value: unknown): string[] {
	if (!Array.isArray(value)) return [];
	const paths = value
		.filter((item): item is string => typeof item === 'string')
		.map((item) => item.trim())
		.filter((item) => item.startsWith('/') && item.length <= MAX_LENGTH && !/[\s?#]/.test(item));
	return [...new Set(paths)].slice(0, MAX_PATHS);
}

/** What applies: "never record" adds up both sides; "only record" from Fita wins, and empty there, the code's. */
export function pagesOf(
	options: { pages?: string[] | undefined; ignorePages?: string[] | undefined },
	settings: { pages?: string[] | undefined; ignorePages?: string[] | undefined } | undefined
): Pages {
	const fromFita = pathList(settings?.pages);
	return {
		pages: fromFita.length ? fromFita : pathList(options.pages),
		ignorePages: [
			...new Set([...pathList(settings?.ignorePages), ...pathList(options.ignorePages)])
		]
	};
}
