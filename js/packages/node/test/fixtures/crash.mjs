// An app that crashes without handling it. Mode (argv[2]): `crash` (nobody handles it), `handled` (the app handles
// it), `sigterm` (stays up and gets SIGTERM), `close-hanging` (the trace never finishes flushing, and close must
// return in time anyway, with the logs sent), `unreachable` (Fita doesn't answer: the app ends on its own at once,
// and close waits only for its timeout), `no-close` (the script ends without calling anything), `full-queues` (the
// same, with some of everything in the queue), `start-only`, `start-only-gc`, `close` and `ready`. The `rejection-*`
// ones leave an unhandled promise rejection, and with `no-sdk` (argv[4]) they run without the SDK, to compare with
// plain Node.
import { fita } from '../../dist/index.js';

const [mode, ingestUrl, withSdk] = process.argv.slice(2);
const host = mode.startsWith('unreachable') ? 'http://127.0.0.1:9' : ingestUrl;
if (withSdk !== 'no-sdk')
	fita.init({
		key: 'fita_br_sec_test1234567890',
		release: 'test',
		host,
		console: false,
		service: 'crash'
	});

if (mode === 'handled') {
	process.on('uncaughtException', () => {
		process.stdout.write('the app handled it\n');
		setTimeout(() => process.exit(0), 300);
	});
}

if (mode === 'unreachable') {
	fita.info('nobody will receive this');
} else if (mode === 'no-close') {
	fita.info('before the end');
	fita.metric('orders', 3, {}, { type: 'counter' });
} else if (mode === 'unreachable-close') {
	fita.info('nobody will receive this');
	process.stdout.write(`${await fita.close(800)}\n`);
} else if (mode === 'close') {
	fita.info('before close');
	process.stdout.write(`${await fita.close(800)}\n`);
} else if (mode === 'start-only') {
	// nothing: the script ends here
} else if (mode === 'start-only-gc') {
	globalThis.gc();
	// Node reports the GC to whoever observes it on a later turn
	await new Promise((done) => setTimeout(done, 50));
} else if (mode === 'ready') {
	process.stdout.write(`ready ${await fita.ready(500)}\n`);
} else if (mode === 'full-queues') {
	fita.captureError(new Error('an error'));
	fita.withUser('u_1', () => fita.track('purchased', { order: 1 }));
	fita.metric('orders', 3, {}, { type: 'counter' });
	for (let i = 0; i < 3000; i++) fita.info(`line ${i}`);
	process.exitCode = 7;
} else if (mode === 'close-hanging') {
	globalThis[Symbol.for('fita.sh/node-tracing')] = {
		current: () => undefined,
		onFlag() {},
		onUser() {},
		onError() {},
		suppress: (fn) => fn(),
		flush: () => new Promise(() => {})
	};
	await fita.ready(2000);
	fita.info('before close');
	process.stdout.write(`${await fita.close(3000)}\n`);
} else if (mode === 'sigterm') {
	fita.info('before sigterm');
	setInterval(() => {}, 1000);
	process.stdout.write('up\n');
} else if (mode === 'rejection' || mode === 'rejection-strict') {
	Promise.reject(new Error('rejected without handling'));
} else if (mode === 'rejection-text') {
	Promise.reject('just text');
} else if (mode === 'rejection-app') {
	process.on('unhandledRejection', (reason) => {
		process.stdout.write(`the app handled it: ${reason.message}\n`);
		setTimeout(() => process.exit(0), 300);
	});
	Promise.reject(new Error('rejected without handling'));
} else if (mode === 'rejection-uncaught-app') {
	process.on('uncaughtException', (error, origin) => {
		process.stdout.write(`the app handled it: ${error.message} (${origin})\n`);
		setTimeout(() => process.exit(0), 300);
	});
	Promise.reject(new Error('rejected without handling'));
} else {
	setTimeout(() => {
		throw new Error('crashed without handling');
	}, 10);
}
