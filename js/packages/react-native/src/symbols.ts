#!/usr/bin/env node
/**
 * The source map upload: `node node_modules/@fita-sh/react-native/dist/symbols.js`. Sends Fita the source map of the app's
 * JavaScript, so that the stack of a production error arrives with the file, line and function its author wrote, and not
 * with those of the Hermes file.
 *
 * It runs in the build (Node 20 or later, which React Native already requires), and never inside the app: the
 * package's `index.js` does not import this file, and the key here is the **secret** one (`FITA_KEY`). The map
 * is the composed one, which React Native puts together from Metro's and Hermes's. Fita finds it by the version
 * and the name of the bundle, the ones the stack carries: that is why `--release` has to be the version the SDK
 * sends. The command only ends with 0 once Fita has read the file. The key never goes to the console or the URL.
 *
 * There is no `bin` in the package, on purpose: a short name calls for `npx`, which outside a project with the
 * package would download from npm the one of whoever registered the name, with the key in the environment.
 */
import { readFileSync, realpathSync } from 'node:fs';
import { basename } from 'node:path';
import { fileURLToPath } from 'node:url';
import { gzipSync } from 'node:zlib';

import { parseKey, regionHost, safeHost } from '../../shared/src/keys.ts';
import { VERSION } from './version.ts';

const MAX_UPLOAD = 95 * 1000 * 1000;
const POLL_MS = 2000;
const POLLS = 450;
const RETRIES = 3;

const USAGE = `Sends Fita the source map of the app's JavaScript, so that error stacks arrive with file and line.

  node node_modules/@fita-sh/react-native/dist/symbols.js <map> --release <version> [--bundle <name>]

  <map>        Metro's combined with Hermes's, which the React Native build writes:
               android/app/build/generated/sourcemaps/react/release/index.android.bundle.map
               on iOS, the SOURCEMAP_FILE of the "Bundle React Native code and images" phase
  --release    the app's version, as the SDK sends it: versionName on Android and
               CFBundleShortVersionString on iOS (default: FITA_RELEASE)
  --bundle     the name of the bundle in the stack (default: the file's, without .map)

FITA_KEY is the secret key (fita_br_sec_…), from the CI environment: the public one, which goes in the
app, does not work here. FITA_HOST changes Fita's address.`;

export type Io = {
	env: Record<string, string | undefined>;
	out: (line: string) => void;
	err: (line: string) => void;
	sleep: (ms: number) => Promise<void>;
};

class Failure extends Error {
	code: number;
	constructor(message: string, code = 1) {
		super(message);
		this.code = code;
	}
}

type Answer = { status: number; retryAfter: number | undefined; body: Record<string, unknown> };

const first = (...values: (string | undefined)[]) =>
	values.map((v) => v?.trim()).find((v) => v !== undefined && v !== '');

function reason({ status, body }: Answer): string {
	const error = body['error'] as { message?: unknown; code?: unknown } | undefined;
	const text = error?.message ?? error?.code;
	return typeof text === 'string' && text !== '' ? text : `Fita answered ${status}`;
}

type Args = { map: string; release: string; bundle: string };

function readArgs(args: string[], env: Io['env']): Args {
	const options: Record<string, string | undefined> = {};
	let map: string | undefined;
	for (let i = 0; i < args.length; i++) {
		const arg = args[i]!;
		const option = /^--(release|bundle)(?:=(.*))?$/.exec(arg);
		if (option) options[option[1]!] = option[2] ?? args[++i];
		else if (arg.startsWith('-') || map !== undefined)
			throw new Failure(`unknown argument "${arg}".\n\n${USAGE}`, 64);
		else map = arg;
	}
	if (map === undefined) throw new Failure(`the path of the map is missing.\n\n${USAGE}`, 64);
	const release = first(options['release'], env['FITA_RELEASE']);
	// without the version, Fita would store the map and no error would ever find it, silently
	if (!release)
		throw new Failure(
			'--release is missing: Fita finds the map by the version the SDK sends with the error.'
		);
	const bundle = first(options['bundle']) ?? basename(map).replace(/\.map$/, '');
	if (!/\.(js)?bundle$/.test(bundle))
		throw new Failure(
			`"${bundle}" does not look like the name of a bundle. Give the one in the stack: --bundle index.android.bundle (Android) or --bundle main.jsbundle (iOS).`
		);
	return { map, release, bundle };
}

function readKey(env: Io['env']): { key: string; host: string } {
	const key = parseKey(env['FITA_KEY']);
	if ('error' in key) throw new Failure(`${key.error}. Put the project's secret key in FITA_KEY.`);
	if (key.kind !== 'secret')
		throw new Failure(
			`the key in FITA_KEY is the public one, which goes in the app and cannot send symbols. Use the secret one (fita_${key.region}_sec_…), kept in your CI secrets.`
		);
	const option = first(env['FITA_HOST']);
	const host = option === undefined ? regionHost(key.region) : safeHost(option);
	if (host === null)
		throw new Failure(
			'FITA_HOST must be HTTPS (HTTP only for this machine): the key cannot go without encryption.'
		);
	return { key: key.value, host };
}

function readMap(path: string): Uint8Array<ArrayBuffer> {
	let raw: Buffer;
	try {
		raw = readFileSync(path);
	} catch {
		throw new Failure(`no map found at ${path}. Build the app in release first.`);
	}
	const body = gzipSync(raw);
	if (body.length > MAX_UPLOAD)
		throw new Failure(`${basename(path)} is over 95 MB compressed, more than Fita reads.`);
	return new Uint8Array(body);
}

async function send(args: string[], io: Io): Promise<void> {
	const { map, release, bundle } = readArgs(args, io.env);
	const { key, host } = readKey(io.env);
	const body = readMap(map);

	const request = async (method: string, path: string): Promise<Answer> => {
		const response = await fetch(`${host}${path}`, {
			method,
			redirect: 'manual',
			headers: {
				authorization: `Bearer ${key}`,
				'user-agent': `fita-sh-react-native/${VERSION}`,
				'content-type': 'application/octet-stream'
			},
			...(method === 'POST' ? { body } : {}),
			signal: AbortSignal.timeout(10 * 60_000)
		});
		const json: unknown = await response.json().catch(() => null);
		const after = Number(response.headers.get('retry-after') ?? Number.NaN);
		return {
			status: response.status,
			retryAfter: after >= 0 ? Math.min(after, 300) : undefined,
			body: json !== null && typeof json === 'object' ? (json as Record<string, unknown>) : {}
		};
	};

	// one request, retried up to 3 times when Fita is down or the network fails
	const ask = async (method: string, path: string): Promise<Answer> => {
		for (let attempt = 0; ; attempt++) {
			let answer: Answer | undefined;
			try {
				answer = await request(method, path);
			} catch {
				// offline, or the connection dropped halfway
			}
			if (answer && answer.status >= 300 && answer.status < 400)
				throw new Failure(
					`${host} answered with a redirect, which the command does not follow. Check FITA_HOST.`
				);
			// a 422 is a file Fita could not read, and the rest of the 4xx, a rejection: repeating changes nothing
			if (answer && answer.status >= 400 && answer.status < 500)
				throw new Failure(`${bundle}: ${reason(answer)}`);
			if (answer && answer.status < 300) return answer;
			const problem = answer ? reason(answer) : `no answer from ${host}`;
			if (attempt >= RETRIES)
				throw new Failure(`${bundle}: ${problem}. Gave up after ${RETRIES + 1} attempts.`);
			const wait = answer?.retryAfter ?? 2 << attempt;
			io.out(`[fita] ${bundle}: ${problem}. Trying again in ${wait} s.`);
			await io.sleep(wait * 1000);
		}
	};

	const query = Object.entries({ release, path: `~/${bundle}`, name: `${bundle}.map` })
		.map(([name, value]) => `${name}=${encodeURIComponent(value)}`)
		.join('&');
	let answer = await ask('POST', `/v1/symbols?${query}`);
	for (let i = 0; answer.body['state'] === 'processing'; i++) {
		const id = answer.body['id'];
		if (typeof id !== 'string' || i >= POLLS)
			throw new Failure(
				`${bundle}: Fita is still reading the map after 15 minutes. Run it again later.`
			);
		await io.sleep(POLL_MS);
		answer = await ask('GET', `/v1/symbols/${encodeURIComponent(id)}`);
	}
	if (answer.body['state'] !== 'ready') throw new Failure(`${bundle}: ${reason(answer)}`);
	io.out(`[fita] ${bundle}: ready (version ${release}).`);
}

/** Runs the command and returns the exit code: 0 only with the map read by Fita. */
export async function run(args: string[], given: Io): Promise<number> {
	// what goes to the console never carries the key, not even when the answer returns it
	const key = given.env['FITA_KEY']?.trim();
	const clean = (line: string) => (key ? line.replaceAll(key, '[redacted]') : line);
	const io: Io = {
		...given,
		out: (line) => given.out(clean(line)),
		err: (line) => given.err(clean(line))
	};
	if (args.includes('--help') || args.includes('-h')) {
		io.out(USAGE);
		return 0;
	}
	try {
		await send(args, io);
		return 0;
	} catch (error) {
		io.err(`[fita] ${error instanceof Error ? error.message : String(error)}`);
		return error instanceof Failure ? error.code : 1;
	}
}

function isMain(): boolean {
	try {
		// pnpm's node_modules is a link to here
		return realpathSync(process.argv[1]!) === fileURLToPath(import.meta.url);
	} catch {
		return false;
	}
}

if (isMain())
	process.exitCode = await run(process.argv.slice(2), {
		env: process.env,
		out: (line) => console.log(line),
		err: (line) => console.error(line),
		sleep: (ms) => new Promise((done) => setTimeout(done, ms))
	});
