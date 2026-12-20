/**
 * The `/v1.js`: `@fita-sh/browser` and the session replay of `@fita-sh/browser-replay` in a script tag, for a site
 * that doesn't use npm. It is the same code as the packages, in a single file, with no imports:
 *
 *   <script src="https://fita.sh/v1.js" data-key="fita_br_pub_…" defer></script>
 *
 * The options go in the tag's attributes (`config.ts`). Once loaded, `window.fita` is the whole client: `track`,
 * `identify`, `info`, `captureError`, `flag`, `consent`… as in the package.
 *
 * It never takes the site down: if something goes wrong here, it becomes a console warning, and the site carries on.
 */

import { start } from './tag.ts';

const PREFIX = '[fita]';

/** The tag that loaded this file. */
function currentScript(): Element | null {
	return document.currentScript ?? document.querySelector('script[data-key][src*="v1.js"]');
}

try {
	start(currentScript());
} catch (error) {
	console.warn(PREFIX, 'the Fita script stopped.', error);
}
