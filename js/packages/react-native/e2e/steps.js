// The steps of the end-to-end test (e2e/README.md, "On mobile"), inside the app. Each step checks the SDK's
// answer and writes `FITA_E2E {"step", "ok", "lines"}` to the device log (console.log, which the SDK does not
// send: by default, only the console's warnings and errors become logs in Fita).
import { fita } from '@fita-sh/react-native';

import { navigationRef } from './navigation';
import config from './generated/config.json';

/** What index.js saw right after init. */
export const before = { newCheckout: null };

const wait = (ms) => new Promise((r) => setTimeout(r, ms));

async function until(condition, ms) {
	for (let i = 0; i < ms / 50; i++) {
		if (condition()) return true;
		await wait(50);
	}
	return condition();
}

async function scenario(check) {
	const run = config.release;
	// 2. before the flags arrive, the fallback; then, ready
	check("flag('new-checkout', false) before the flags: false", before.newCheckout === false);
	check('ready(5000): true', (await fita.ready(5000)) === true);
	// 3. the user, and their flags
	fita.identify('u_4932', { email: 'ana@example.com', company: 'Shop X' });
	check('ready(5000) after identify: true', (await fita.ready(5000)) === true);
	// 4. the flag marked for mobile turns on; the server one does not arrive
	check("flag('new-checkout', false): true", fita.flag('new-checkout', false) === true);
	check("flag('internal-limit', false): false", fita.flag('internal-limit', false) === false);
	// 5. the checkout screen, through React Navigation
	await until(() => navigationRef.isReady(), 5000);
	navigationRef.navigate('checkout');
	check(
		'the checkout screen opened',
		await until(() => navigationRef.getCurrentRoute()?.name === 'checkout', 5000)
	);
	// 6. the event, the log with what must not leak and the error with a cause
	fita.track('purchased', { revenue: 129.9, order: 88231 });
	fita.info('charging order', { order: 88231, password: 'must-not-leak', cpf: '529.982.247-25' });
	// the credential in the middle of the text, and a text built to hang a regular expression: on Hermes, its
	// own interpreter does the work
	const started = Date.now();
	fita.info(`Bearer must-not-leak1 at /x?${'key'.repeat(10_000)} a=1`);
	const long = new Error(`${' '.repeat(30_000)}x`);
	// another type: with the same one, in the same function, Fita would group it with the error below
	long.name = 'LongText';
	fita.captureError(long);
	const took = Date.now() - started;
	check(`a 30 KB text does not hold up the app (${took} ms)`, took < 1000);
	const error = new Error(`gateway down ${run}`);
	error.cause = new Error('database timeout');
	check(
		'captureError returns the event id',
		typeof fita.captureError(error, { order: 88231 }) === 'string'
	);
	// 7. the log the SDK catches by itself: the app's console
	console.warn('order 88231 confirmed');
	// 8. the call to the app's API carries the traceparent, with the device's mark (the fake shop of
	// e2e/react-native.sh answers with the header it got)
	const traceparent = await fetch(`${config.shop}/order`).then((r) => r.text(), String);
	check(
		"the shop got the traceparent with the device's mark",
		/^00-[0-9a-f]{32}-f17af17a[0-9a-f]{8}-01$/.test(traceparent)
	);
	// 9. close
	check('close(10000): true', (await fita.close(10000)) === true);
}

// the error escapes in a timer, unhandled, as in a real app: the app closes here
async function crash() {
	setTimeout(() => {
		throw new Error(`unhandled crash ${config.release}`);
	}, 500);
	await wait(30_000);
	throw new Error('the app did not close with the unhandled error');
}

// the next launch: the SDK sends what was stored on the device
async function reopen(check) {
	check('close(10000): true (the stored error was sent)', (await fita.close(10000)) === true);
}

const STEPS = { scenario, crash, reopen };

export async function run(step) {
	// opened without a step (from the icon, or by the system): this is not the test
	if (!step) return;
	const lines = [];
	let ok = true;
	const check = (what, right) => {
		lines.push(`${right ? '✓' : '✕'} ${what}`);
		if (!right) ok = false;
	};
	try {
		const fn = STEPS[step];
		if (!fn) check(`known step: ${step}`, false);
		else await fn(check);
	} catch (e) {
		check(`the step ran without an error: ${e}`, false);
	}
	const result = JSON.stringify({ step, ok, lines });
	console.log(`FITA_E2E ${result}`);
	// on the iOS simulator the device log is out of the script's reach: the result also goes to the fake shop,
	// when there is one (e2e/react-native-ios.sh)
	await fetch(`${config.shop}/result`, { method: 'POST', body: result }).catch(() => {});
}
