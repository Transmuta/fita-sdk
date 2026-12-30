// The steps of the end-to-end test (e2e/README.md, "On mobile"), inside the app. Each step checks the SDK's
// answer and writes `FITA_E2E {"step", "ok", "lines"}` to the device log (console.log, which the SDK does not
// send: by default, only the console's warnings and errors become logs in Fita).
import { Platform } from 'react-native';
import { fita } from '@fita-sh/react-native';

import { navigationRef } from './navigation';
import { replay } from './replay';
import config from './generated/config.json';

/** What index.js saw right after init. */
export const before = { newCheckout: null };

/**
 * Says `FITA_SPAN {"name"}` for each start and screen of the device traces, in the device log and to the fake shop
 * (the simulator's log is out of the script's reach). What the SDK sends doesn't change.
 */
export function seen(item) {
	if (item.type === 'span' && item.data.attributes['fita.action'] !== 'request') {
		const text = JSON.stringify({ name: item.data.name });
		console.log(`FITA_SPAN ${text}`);
		if (config.shop && Platform.OS === 'ios')
			fetch(`${config.shop}/span`, { method: 'POST', body: text }).catch(() => {});
	}
	return item;
}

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
	// nobody taps in the first instant: the SDK looks for the navigation every 100 ms, and the time of a screen that
	// opens before it is found is not measured
	await wait(500);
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
	// the session recording takes at most one picture a second: the checkout is there long enough for some
	await wait(3000);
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

// the device traces: screens through the real React Navigation, and requests through React Native's own fetch and
// XMLHttpRequest. What went out, with the times, is checked by e2e/fake_fita.py
async function traces(check) {
	await until(() => navigationRef.isReady(), 5000);
	await wait(2000);
	const go = async (name, params) => {
		navigationRef.navigate(name, params);
		await wait(700);
	};
	await go('checkout');
	// other parameters, the same screen: nothing
	navigationRef.setParams({ coupon: 'must-not-leak' });
	await wait(700);
	await go('slow');
	navigationRef.goBack();
	await wait(700);
	await fetch(`${config.shop}/orders/8123?token=must-not-leak`).catch(() => {});
	await new Promise((done) => {
		const xhr = new XMLHttpRequest();
		xhr.onloadend = done;
		xhr.open('POST', `${config.shop}/pay`);
		// without it, React Native for Android refuses a text body
		xhr.setRequestHeader('content-type', 'text/plain');
		xhr.send('must-not-leak');
	});
	await fetch(`${config.shop}/wait/300`).catch(() => {});
	await fetch(`${config.shop}/fail/503`).catch(() => {});
	// nobody listens there
	await fetch('http://127.0.0.1:9/nobody').catch(() => {});
	const abort = new AbortController();
	setTimeout(() => abort.abort(), 200);
	await fetch(`${config.shop}/wait/5000`, { signal: abort.signal }).catch(() => {});
	await new Promise((done) => {
		const xhr = new XMLHttpRequest();
		xhr.onloadend = done;
		xhr.timeout = 300;
		xhr.open('GET', `${config.shop}/wait/5001`);
		xhr.send();
	});
	check('close(10000): true', (await fita.close(10000)) === true);
}

const STEPS = { scenario, crash, reopen, traces, replay };

let started = false;

export async function run(step) {
	// opened without a step (from the icon, or by the system): this is not the test. And an activity the system
	// recreated mounts the app again in the same JavaScript, where the step is already running
	if (!step || started) return;
	started = true;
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
