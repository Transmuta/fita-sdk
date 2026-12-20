/**
 * `@fita-sh/browser-replay`: session replay for the Fita browser SDK, built on rrweb.
 *
 *   import { fita } from '@fita-sh/browser'
 *   import { replay } from '@fita-sh/browser-replay'
 *
 *   fita.init({ key: 'fita_br_pub_…', replay: replay({ sampleRate: 0.1, onError: 1 }) })
 *
 * It is separate from `@fita-sh/browser` because it brings in rrweb, which is third-party code and most of
 * the size: whoever does not record sessions loads none of it. Sending, the key, the visit and consent are
 * those of the main package; the recording only starts with consent, and stops (throwing away what it
 * stored) when consent is withdrawn. All text and all media are sent hidden by default, and form fields are
 * never sent, not even with the options.
 */

import { fraction } from '../../shared/src/options.ts';
import { makePolicy, type RedactOptions, type RedactRule } from '../../shared/src/redact.ts';
import { localStore, randomId } from '../../shared/src/store.ts';
import type { ReplayHandle } from './config.ts';
import { pagesOf } from './pages.ts';
import { Recorder } from './recorder.ts';
import { claimRecorder, decideRecording, type Visit } from './visit.ts';

export type { ReplayHandle } from './config.ts';

export type ReplayOptions = {
	/** The fraction of visits recorded from the start: 0.1 by default. */
	sampleRate?: number | undefined;
	/** The fraction of the others that start recording at the first error, with the last minute before it: 1. */
	onError?: number | undefined;
	/** Hides all the page's text (`*` in place of each letter). On by default. */
	maskAllText?: boolean | undefined;
	/** Replaces images, videos, `svg`, `canvas` and `iframe` with blocks of the same size. On by default. */
	blockAllMedia?: boolean | undefined;
	/**
	 * The only pages recorded, by path, with `*` for any stretch (`['/checkout/*']`). Empty or left out: all of them.
	 * The list chosen in Fita wins over this one.
	 */
	pages?: string[] | undefined;
	/**
	 * The pages never recorded (`['/account/*', '/admin/*']`). It wins over everything, the visit with an error
	 * included, and adds up with the list chosen in Fita. The visit goes on, and the page shows up as not recorded.
	 */
	ignorePages?: string[] | undefined;
};

/** What `@fita-sh/browser` hands to the recording when it starts. */
export type ReplayContext = {
	key: string;
	host: string;
	env: string;
	visit: Visit;
	personId: string | null;
	/**
	 * What was chosen in Fita, without deploying the site again: it wins over the options here, and whatever
	 * was not chosen there stays with them. Turned off there, it does not record.
	 */
	settings?:
		| {
				enabled: boolean;
				sampleRate: number | undefined;
				onError: number | undefined;
				pages?: string[] | undefined;
				ignorePages?: string[] | undefined;
		  }
		| undefined;
	/** The `redact` option of `fita.init`: what disappears from the log also disappears from the recording. */
	redact?: RedactRule[] | RedactOptions | undefined;
	warn(message: string, error?: unknown): void;
};

export type ReplayIntegration = {
	readonly name: 'replay';
	start(context: ReplayContext): ReplayHandle | null;
};

/** The fractions that apply (`contract/browser.json`), or `null` with session replay turned off in Fita. */
export function ratesOf(
	options: ReplayOptions,
	settings: ReplayContext['settings']
): { sampleRate: number; onError: number } | null {
	if (settings && !settings.enabled) return null;
	return {
		sampleRate: fraction(settings?.sampleRate ?? options.sampleRate) ?? 0.1,
		onError: fraction(settings?.onError ?? options.onError) ?? 1
	};
}

/** Session replay, to pass in `fita.init({ replay: replay({...}) })`. */
export function replay(options: ReplayOptions = {}): ReplayIntegration {
	return {
		name: 'replay',
		start(context) {
			const rates = ratesOf(options, context.settings);
			if (!rates) return null;
			const storage = localStore();
			if (!storage) return null;
			const config = {
				key: context.key,
				host: context.host,
				env: context.env,
				...rates,
				maskText: options.maskAllText !== false,
				blockMedia: options.blockAllMedia !== false,
				...pagesOf(options, context.settings),
				policy: makePolicy(context.redact)
			};
			const mode = decideRecording(storage, context.visit.sessionId, config);
			if (mode === 'off') return null;
			const tab = randomId();
			if (!claimRecorder(storage, context.visit.sessionId, tab, Date.now()) && mode === 'record')
				return null;
			const recorder = new Recorder({
				config,
				visit: context.visit,
				mode,
				tab,
				storage,
				warn: (message, error) => context.warn(message, error)
			});
			recorder.start();
			if (context.personId) recorder.identify(context.personId);
			return recorder;
		}
	};
}
