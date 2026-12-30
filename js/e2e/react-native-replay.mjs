// The proof of the session recording in React Native (e2e/react-native.sh replay, e2e/react-native-ios.sh replay): follows the app through its screens
// (packages/react-native/e2e/replay.js), keeps how each one really is, touches it, and then looks at the pictures that
// arrived at the stand-in for Fita. What is typed or picked is different in each pair of screens; the pictures of the two
// have to be the same. Chromium reads the pictures.
//
//   node js/e2e/react-native-replay.mjs android <adb> <serial> <folder of fake_fita.py> <where the pictures go>
//   node js/e2e/react-native-replay.mjs ios <simulator> <port of the fake shop> <folder of fake_fita.py> <where the pictures go>
//
// On iOS the app touches itself, where it says (AppDelegate.swift), and tells the fake shop, which is here, what would be
// in the log.
import { execFileSync, spawn } from 'node:child_process';
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { createInterface } from 'node:readline';

import { chromium } from 'playwright-core';

const [system, one, two, sent, folder] = process.argv.slice(2);
const isIos = system === 'ios';
const SECRETS = ['47119034', '17414309'];
mkdirSync(folder, { recursive: true });
const run = (file, ...args) =>
	execFileSync(file, args, { maxBuffer: 64 * 1024 * 1024, timeout: 60_000 });
const device = (...args) => run(one, '-s', two, ...args);
const wait = (ms) => new Promise((r) => setTimeout(r, ms));
const requests = () =>
	existsSync(`${sent}/sent.jsonl`)
		? readFileSync(`${sent}/sent.jsonl`, 'utf8').trim().split('\n').filter(Boolean)
		: [];
/** What the steps before this one sent. */
const before = requests().length;

let failed = false;
function check(what, right) {
	console.log(`  ${right ? '✓' : '✕'} ${what}`);
	if (!right) failed = true;
}

/** Each screen: when it was there, where it was touched, and how it really was. */
const screens = new Map();
/** On iOS, the touches the app made on itself. */
const made = [];
let result;

async function look({ name, at, taps }) {
	screens.set(name, { from: at, to: Infinity, taps });
	await wait(3000);
	const file = `${folder}/${name}.png`;
	if (isIos) run('xcrun', 'simctl', 'io', one, 'screenshot', file);
	else writeFileSync(file, device('exec-out', 'screencap', '-p'));
	screens.get(name).real = readFileSync(file);
	if (!isIos) for (const [x, y] of taps) device('shell', 'input', 'tap', String(x), String(y));
}

/** One line of what the app says. `true` for the last one. */
function hear(line) {
	const [, what, json] =
		/(FITA_LOOK|FITA_LEFT|FITA_TOUCHED|FITA_E2E) (.*)$/.exec(line.trimEnd()) ?? [];
	if (what === 'FITA_LOOK')
		look(JSON.parse(json)).catch((e) => check(`the screen could be looked at: ${e}`, false));
	if (what === 'FITA_LEFT') {
		const { name, at } = JSON.parse(json);
		if (screens.has(name)) screens.get(name).to = at;
	}
	if (what === 'FITA_TOUCHED') made.push({ at: Date.now(), ...JSON.parse(json) });
	if (what === 'FITA_E2E') result = JSON.parse(json);
	return what === 'FITA_E2E';
}

async function followIos() {
	const ended = Promise.withResolvers();
	const shop = createServer((req, res) => {
		let body = '';
		req.on('data', (chunk) => (body += chunk));
		req.on('end', () => {
			res.end('ok');
			if (req.url === '/look') hear(body);
			if (req.url === '/result' && hear(`FITA_E2E ${body}`)) ended.resolve();
		});
	});
	await new Promise((r) => shop.listen(Number(two), '127.0.0.1', r));
	const launch = ['launch', '--terminate-running-process', one, 'sh.fita.scenario.rn'];
	run('xcrun', 'simctl', ...launch, '-step', 'replay');
	const late = setTimeout(ended.resolve, 8 * 60_000);
	await ended.promise;
	clearTimeout(late);
	shop.closeAllConnections();
	shop.close();
}

async function followAndroid() {
	const log = spawn(one, [
		'-s',
		two,
		'logcat',
		'-s',
		'ReactNativeJS:I',
		'AndroidRuntime:E',
		'libc:F',
		'DEBUG:F'
	]);
	const late = setTimeout(() => log.kill(), 8 * 60_000);
	for await (const line of createInterface({ input: log.stdout })) {
		// how the app fell, if it did: by an exception, or by a signal
		if (/ (AndroidRuntime|libc|DEBUG) *:/.test(line)) console.log(line.trimEnd());
		if (hear(line)) break;
	}
	clearTimeout(late);
	log.kill();
}

/** What runs in Chromium, which has the canvas. */
function tools() {
	const light = (d, i) => (d[i] * 3 + d[i + 1] * 6 + d[i + 2]) / 10;
	async function pixels(url, width) {
		const image = new Image();
		image.src = url;
		await image.decode();
		const w = width ?? image.width;
		const h = Math.round((image.height * w) / image.width);
		const canvas = new OffscreenCanvas(w, h);
		const context = canvas.getContext('2d');
		context.drawImage(image, 0, 0, w, h);
		return { w, h, d: context.getImageData(0, 0, w, h).data };
	}
	/** Places of another colour, each as thick as the stroke of a letter. */
	function different(a, b) {
		if (a.w !== b.w || a.h !== b.h) return -1;
		const other = (x, y) => {
			const i = (y * a.w + x) * 4;
			return (
				Math.abs(a.d[i] - b.d[i]) +
					Math.abs(a.d[i + 1] - b.d[i + 1]) +
					Math.abs(a.d[i + 2] - b.d[i + 2]) >
				120
			);
		};
		let n = 0;
		for (let y = 0; y < a.h - 1; y++)
			for (let x = 0; x < a.w - 1; x++)
				if (other(x, y) && other(x + 1, y) && other(x, y + 1) && other(x + 1, y + 1)) n++;
		return n;
	}
	/** Along the rows, how many times the light changes and is back within a few points: the strokes of letters. */
	function strokes({ w, h, d }, from = 0, to = 1, found = () => {}) {
		let n = 0;
		for (let y = Math.floor(h * from); y < Math.floor(h * to); y += 2) {
			const at = (x) => light(d, (y * w + x) * 4);
			for (let x = 1; x < w - 8; x++) {
				const before = at(x - 1);
				if (Math.abs(at(x + 1) - before) < 40) continue;
				for (let s = 2; s <= 7; s++)
					if (Math.abs(at(x + s) - before) < 15) {
						n++;
						found(x, y);
						x += s;
						break;
					}
			}
		}
		return n;
	}
	/** The strokes that another picture does not have in the same place. */
	function strokesBeyond(a, b) {
		const there = new Set();
		if (a.w === b.w && a.h === b.h)
			strokes(b, 0, 1, (x, y) => {
				for (let dy = -2; dy <= 2; dy += 2)
					for (let dx = -2; dx <= 2; dx++) there.add((y + dy) * b.w + x + dx);
			});
		let n = 0;
		strokes(a, 0, 1, (x, y) => (n += there.has(y * a.w + x) ? 0 : 1));
		return n;
	}
	/** Points of a band of the picture that are not like its first one. */
	function shapes({ w, h, d }, from, to) {
		const first = Math.floor(h * from) * w * 4;
		let n = 0;
		for (let i = first; i < Math.floor(h * to) * w * 4; i += 4)
			if (Math.abs(light(d, i) - light(d, first)) > 40) n++;
		return n;
	}
	globalThis.shapes = async (url, from, to) => shapes(await pixels(url), from, to);
	globalThis.compare = async (one, two, width) =>
		different(await pixels(one, width), await pixels(two, width));
	globalThis.thin = async (url, from, to, width) => strokes(await pixels(url, width), from, to);
	globalThis.beyond = async (a, b) => strokesBeyond(await pixels(a), await pixels(b));
}

function arrived() {
	const chunks = requests()
		.slice(before)
		.map((line) => JSON.parse(line))
		.filter((r) => r.path.startsWith('/v1/replay') && r.method === 'POST')
		.map((r) => JSON.parse(r.body));
	const pictures = new Map();
	const marks = [];
	for (const chunk of chunks)
		for (const e of chunk.events) {
			const path = chunk.path.slice(1);
			const src =
				e.type === 3
					? e.data.attributes[0].attributes.src
					: e.type === 2
						? e.data.node.childNodes[1].childNodes[1].childNodes[0].attributes.src
						: undefined;
			if (src) {
				const span = screens.get(path);
				// one of the way out may have something else in it
				if (span && (e.timestamp < span.from || e.timestamp > span.to)) continue;
				pictures.set(path, [...(pictures.get(path) ?? []), src]);
			} else if (e.type === 5) marks.push({ path, ...e.data.payload });
		}
	return { chunks, pictures, marks };
}

const url = (png) => `data:image/png;base64,${png.toString('base64')}`;

await (isIos ? followIos() : followAndroid());
for (const line of result?.lines ?? []) console.log(`  ${line}`);
check('the app went through every screen', result?.ok === true);
await wait(5000);

const { chunks, pictures, marks } = arrived();
// on GitHub's Mac, the Chrome that is there
const browser = await chromium.launch(isIos ? { channel: 'chrome' } : { headless: true });
try {
	const page = await browser.newPage();
	await page.evaluate(tools);
	const compare = (...a) => page.evaluate((a) => globalThis.compare(...a), a);
	const thin = (...a) => page.evaluate((a) => globalThis.thin(...a), a);
	const beyond = (...a) => page.evaluate((a) => globalThis.beyond(...a), a);
	const last = (name) => pictures.get(name)?.at(-1);
	const keep = (name) => {
		const src = last(name);
		const [type, data] = src?.split(',') ?? [];
		const end = type?.includes('jpeg') ? 'jpg' : 'webp';
		if (data) writeFileSync(`${folder}/${name}-sent.${end}`, Buffer.from(data, 'base64'));
	};
	const real = (name) => screens.get(name)?.real;

	for (const name of [
		'shop',
		'answers',
		'colours',
		'bottom',
		'keypad',
		'modal',
		'keyboard',
		'shown'
	]) {
		const [a, b] = [`${name}-a`, `${name}-b`];
		keep(a);
		keep(b);
		if (!last(a) || !last(b) || !real(a) || !real(b)) {
			check(
				`${name}: there are pictures (${pictures.get(a)?.length}, ${pictures.get(b)?.length})`,
				false
			);
			continue;
		}
		const other = await compare(last(a), last(b));
		check(
			`${name}: the same picture with the other secret and answers (${other} points differ)`,
			other === 0
		);
		// the control: the same search, on the real screens
		const seen = await compare(url(real(a)), url(real(b)), 480);
		check(`${name}: the real screens do differ (${seen} points)`, seen > 100);
		if (name === 'shown') continue;
		const letters = await thin(url(real(a)), 0, 1, 480);
		const left = await thin(last(a));
		check(
			`${name}: ${left} strokes as thin as a letter's; the real screen has ${letters}`,
			letters > 100 && left * 50 <= Math.max(letters, 500)
		);
	}
	for (const name of ['modal', 'keyboard', 'answers'])
		if (last('shop-a') && last(`${name}-a`)) {
			const over = await compare(last('shop-a'), last(`${name}-a`));
			check(`${name}: it can be told from the shop (${over} points)`, over > 9_000);
		}
	for (const name of ['scrolling', 'animating', 'moving-shown']) {
		keep(name);
		const all = pictures.get(name) ?? [];
		let worst = 0;
		// between two frames a slow device stands still, and then what the app chose to show is seen: that, in its place,
		// and nothing else
		const chosen = name === 'moving-shown' && last('shown-a');
		for (const src of all)
			worst = Math.max(worst, await (chosen ? beyond(src, chosen) : thin(src)));
		check(
			`${name}: ${all.length} pictures, none with strokes (the worst has ${worst})`,
			// over the chosen text, half of the strokes of another one are where it has some too
			all.length >= 2 && worst <= (chosen ? 20 : 60)
		);
	}
	// the names of the tabs, and the mark of the open one: what says it is a tab is not covered as an answer
	const tabs = last('shop-a')
		? await page.evaluate((src) => globalThis.shapes(src, 0.115, 0.15), last('shop-a'))
		: 0;
	check(`shop: the tabs can be followed (${tabs} points)`, tabs > 450);
	const behind = last('modal-a')
		? await page.evaluate((src) => globalThis.shapes(src, 0.2, 0.7), last('modal-a'))
		: 0;
	check(`modal: the screen is seen behind its shade (${behind} points)`, behind > 450);
	const read = last('shown-a') ? await thin(last('shown-a'), 0.05, 0.3) : 0;
	check(`shown: what the app chose to show can be read (${read} strokes)`, read > 100);
} finally {
	await browser.close();
}

const touches = (name) => marks.filter((m) => m.path === name && 'click rage'.includes(m.kind));
for (const name of ['shop-a', 'modal-a']) {
	const { from, to } = screens.get(name) ?? {};
	if (isIos)
		check(
			`${name}: the touch was made`,
			made.filter(({ at }) => at >= from && at <= to).length === 1
		);
	check(
		`${name}: the touch on the button is told ${JSON.stringify(touches(name))}`,
		touches(name).length === 1
	);
}
for (const name of ['answers', 'colours', 'bottom', 'keypad'])
	check(
		`${name}: the touch is not, and it was made`,
		touches(`${name}-a`).length + touches(`${name}-b`).length === 0 &&
			screens.get(`${name}-a`)?.taps.length > 0
	);
check(
	'a screen that is never recorded left nothing',
	screens.has('pin-a') && !chunks.some((c) => c.path.startsWith('/pin'))
);
const errors = marks.filter((m) => m.kind === 'error');
check(
	`the error is there once, redacted, with its place ${JSON.stringify(errors)}`,
	errors.length === 1 &&
		errors[0].message === 'TypeError: cart is empty, password=[redacted]' &&
		/:\d+$/.test(errors[0].where)
);
const visits = new Set(chunks.map((c) => `${c.visitor_id} ${c.session_id}`));
const events = requests()
	.slice(before)
	.map((line) => JSON.parse(line))
	.filter((r) => r.path.startsWith('/v1/events'))
	.flatMap((r) => JSON.parse(r.body));
check(
	`the visit is the one of the events (${visits.size})`,
	visits.size === 1 &&
		events.length > 0 &&
		events.every((e) => visits.has(`${e.visitor_id} ${e.session_id}`))
);
const text = JSON.stringify(chunks, (key, value) =>
	key === 'timestamp' || key === 'started_at' || key === 'src' ? undefined : value
);
check(
	'no secret is in any text of what left',
	SECRETS.every((secret) => !text.includes(secret.slice(4)))
);
process.exitCode = failed ? 1 : 0;
