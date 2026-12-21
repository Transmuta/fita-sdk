// One span per name received (argv[2], in JSON), with the same text in the event and in the status message.
import { trace } from '@opentelemetry/api';
import { fita } from '../../../node/dist/index.js';

const [names, host] = process.argv.slice(2);
fita.init({
	key: 'fita_br_sec_test1234567890',
	release: 'test',
	host,
	console: false,
	service: 'names'
});
const tracer = trace.getTracer('names');
for (const name of JSON.parse(names)) {
	const span = tracer.startSpan(name);
	span.addEvent(name);
	span.setStatus({ code: 2, message: name });
	span.end();
}
await fita.close(5000);
