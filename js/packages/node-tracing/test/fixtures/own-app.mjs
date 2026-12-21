// An app that already sets up its own OpenTelemetry and adds Fita's processor to it. startTracing, called by mistake,
// only warns: there is still a single OpenTelemetry, the app's.
import { SpanKind, context, trace } from '@opentelemetry/api';
import { AsyncLocalStorageContextManager } from '@opentelemetry/context-async-hooks';
import { TracerProvider } from '@opentelemetry/sdk-trace';

import { fita } from '../../../node/dist/index.js';
import { fitaSpanProcessor, startTracing } from '../../dist/index.js';

context.setGlobalContextManager(new AsyncLocalStorageContextManager().enable());
trace.setGlobalTracerProvider(new TracerProvider({ spanProcessors: [fitaSpanProcessor()] }));
startTracing();

const [host] = process.argv.slice(2);
fita.init({
	key: 'fita_br_sec_test1234567890',
	release: 'test',
	host,
	service: 'own-app',
	console: false
});
await fita.ready(3000);

trace.getTracer('app').startActiveSpan('POST /order', { kind: SpanKind.SERVER }, (span) => {
	fita.withUser('u2', () => {
		fita.flag('new-checkout', false);
		fita.info("in the app's OpenTelemetry");
	});
	span.end();
});
process.stdout.write(`${await fita.close(5000)}\n`);
