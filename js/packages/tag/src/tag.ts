/** Turns on the `@fita-sh/browser` client from the tag's attributes, with session replay. */

import { fita, type Fita } from '../../browser/src/index.ts';
import { replay } from '../../browser-replay/src/index.ts';
import { readTag } from './config.ts';

declare global {
	interface Window {
		fita?: Fita;
	}
}

const PREFIX = '[fita]';

/** Turns Fita on from the tag. Returns whether it did. */
export function start(
	script: { getAttribute(name: string): string | null } | null,
	target: { fita?: Fita } = window,
	client: Fita = fita
): boolean {
	if (target.fita) {
		console.warn(
			PREFIX,
			'Fita is already on in this page (through the package or another tag): this tag does nothing.'
		);
		return false;
	}
	const config = readTag(script);
	if (!config) {
		console.warn(PREFIX, 'without the public key in data-key, the Fita script stays off.');
		return false;
	}
	client.init({
		...config.options,
		...(config.replay ? { replay: replay(config.replay) } : {})
	});
	target.fita = client;
	return true;
}
