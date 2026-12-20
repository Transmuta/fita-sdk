/**
 * This package's side of the link with `@fita-sh/node`: the delivery point it publishes in `fita.init`, with the
 * sending, the key, the redaction and the queue. Before `init` (or without it), there is no such point.
 */

import { oncePerMinute } from '../../shared/src/once.ts';
import { fraction } from '../../shared/src/options.ts';
import { attempt } from '../../shared/src/safe.ts';
import { registry, SINK, type SpanSink } from '../../shared/src/tracing-link.ts';

/** The main package's delivery point, when it is on. */
export const sink = (): SpanSink | undefined => registry[SINK];

const mayWarn = oncePerMinute();

/** Warns once a minute per topic: through the main package or, before `init`, on stderr. */
export function warn(topic: string, message: string): void {
	attempt(() => {
		const s = sink();
		if (s?.warn) s.warn(topic, message);
		else if (mayWarn(topic)) process.stderr.write(`[fita] ${message}\n`);
	}, undefined);
}

/**
 * The sampled fraction: `FITA_SAMPLE_RATE`, the `sampleRate` of `fita.init`, this package's, or 1. Read for each
 * trace, because `fita.init` usually comes after `startTracing`.
 */
export function sampleRate(option: number | undefined): number {
	const fromInit = attempt(() => fraction(sink()?.sampleRate?.()), undefined);
	return fraction(process.env['FITA_SAMPLE_RATE']) ?? fromInit ?? fraction(option) ?? 1;
}
