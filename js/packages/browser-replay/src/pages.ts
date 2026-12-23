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
/**
 * The longest page path compared: each comparison costs path × pattern, and a longer path (no page anyone needs
 * recorded) is simply not recorded.
 */
const MAX_PAGE = 2048;

export type Pages = { pages: string[]; ignorePages: string[] };

/**
 * Does `path` fit `pattern` (with `*`, any stretch; without it, the same path)? A greedy walk that only goes back to
 * the last `*`, and not a regular expression: a pattern from Fita with many stars can't freeze the page.
 */
export function matches(pattern: string, path: string): boolean {
	let p = 0;
	let s = 0;
	let star = -1;
	let resume = 0;
	while (s < path.length) {
		if (p < pattern.length && pattern[p] !== '*' && pattern[p] === path[s]) {
			p++;
			s++;
		} else if (p < pattern.length && pattern[p] === '*') {
			star = p++;
			resume = s;
		} else if (star !== -1) {
			p = star + 1;
			s = ++resume;
		} else {
			return false;
		}
	}
	while (p < pattern.length && pattern[p] === '*') p++;
	return p === pattern.length;
}

/** Is the page at `path` recorded? A path longer than 2,048 characters never is. */
export function recorded(path: string, { pages, ignorePages }: Pages): boolean {
	if (path.length > MAX_PAGE) return false;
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
