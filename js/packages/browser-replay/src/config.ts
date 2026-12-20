/**
 * What the recording needs to know: where to send (the public key and the host, from `@fita-sh/browser`)
 * and what to hide. The default is Sentry's: all text and all media hidden; the site releases what it wants
 * to show (`maskAllText: false`, `blockAllMedia: false`, or a part of the page with `data-fita-unmask`).
 */
import type { Policy } from '../../shared/src/redact.ts';

export type ReplayConfig = {
	key: string;
	host: string;
	env: string;
	sampleRate: number;
	onError: number;
	maskText: boolean;
	blockMedia: boolean;
	/** Where to record (`./pages.ts`): the only pages recorded (empty: all) and the ones never recorded. */
	pages: string[];
	ignorePages: string[];
	/** The redaction of texts: the same as for the site's logs. */
	policy: Policy;
};

/** What `@fita-sh/browser` calls on the recording. */
export type ReplayHandle = {
	identify(personId: string): void;
	navigate(): void;
	error(message: string): void;
	stop(discard: boolean): void;
	flush(): void;
};
