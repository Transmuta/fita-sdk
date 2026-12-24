/** The end of OpenTelemetry that hands the spans to `@fita-sh/node`, instead of opening a network path of its own. */

import type { ReadableSpan, SpanExporter } from '@opentelemetry/sdk-trace';

import type { SpanSink } from '../../shared/src/tracing-link.ts';
import { resourceSpans } from './otlp.ts';
import { sink } from './sink.ts';
import { VERSION } from './version.ts';

const MAX_WAITING = 2000;

/** Whose the spans are: the service, the environment and the release from `fita.init`. */
function resourceOf(s: SpanSink): Record<string, unknown> {
	const { service, env, release } = s.resource();
	return {
		'service.name': service,
		'deployment.environment.name': env,
		'telemetry.sdk.name': 'fita-sh',
		'telemetry.sdk.language': 'nodejs',
		'telemetry.sdk.version': VERSION,
		...(release ? { 'service.version': release } : {})
	};
}

/** Hands the spans to the main package; before `fita.init`, keeps up to 2,000. */
export class FitaExporter implements SpanExporter {
	private waiting: ReadableSpan[] = [];

	export(spans: ReadableSpan[], done: (result: { code: number }) => void): void {
		try {
			const all = [...this.waiting, ...spans];
			const s = sink();
			this.waiting = s ? [] : all.slice(-MAX_WAITING);
			if (s)
				s.sendSpans(resourceSpans(all, resourceOf(s), (a) => s.clean(a), s.fullPaths?.() === true));
		} catch {
			// tracing never takes the app down
		}
		done({ code: 0 });
	}

	shutdown(): Promise<void> {
		return Promise.resolve();
	}
}
