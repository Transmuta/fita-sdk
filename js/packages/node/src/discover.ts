/**
 * What the SDK finds out about the app by itself, when the code doesn't say: the service name, the release and
 * whether it runs in a function. All from the environment and `package.json`, with no network.
 */

import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';

/** An environment variable, without the spaces at its ends; an empty one counts as missing. */
export function env(name: string): string | undefined {
	const value = process.env[name]?.trim();
	return value ? value : undefined;
}

/** The `name` of the nearest `package.json`, going up from `dir`; what lives in `node_modules` isn't the app's. */
function packageName(dir: string): string | undefined {
	let current = dir;
	for (let i = 0; i < 20; i++) {
		if (current.split(/[\\/]/).includes('node_modules')) return undefined;
		try {
			const pkg = JSON.parse(readFileSync(join(current, 'package.json'), 'utf8')) as {
				name?: unknown;
			};
			if (typeof pkg.name === 'string' && pkg.name.trim()) return pkg.name.trim();
		} catch {
			// no package.json here (or unreadable): go up
		}
		const up = dirname(current);
		if (up === current) return undefined;
		current = up;
	}
	return undefined;
}

/**
 * The service, without the option or `FITA_SERVICE`: `OTEL_SERVICE_NAME`, the name of the app's package (from
 * `npm run`, or the `package.json` nearest to the script and then to the current directory) or `node`.
 */
export function discoverService(): string {
	const named = env('OTEL_SERVICE_NAME') ?? env('npm_package_name');
	if (named) return named;
	const main = process.argv[1];
	return (main ? packageName(dirname(main)) : undefined) ?? packageName(process.cwd()) ?? 'node';
}

// the commit, as each deploy platform reports it
const RELEASE = [
	'VERCEL_GIT_COMMIT_SHA',
	'RENDER_GIT_COMMIT',
	'RAILWAY_GIT_COMMIT_SHA',
	'HEROKU_SLUG_COMMIT',
	'SOURCE_VERSION',
	'GITHUB_SHA',
	'CI_COMMIT_SHA'
];

/** The app's release, without the option or `FITA_RELEASE`: the commit the deploy platform reports. */
export function discoverRelease(): string | undefined {
	for (const name of RELEASE) {
		const value = env(name);
		if (value) return value;
	}
	return undefined;
}

const SERVERLESS = [
	'AWS_LAMBDA_FUNCTION_NAME',
	'VERCEL',
	'K_SERVICE',
	'FUNCTIONS_WORKER_RUNTIME',
	'NETLIFY'
];

/** Is the process a function, which freezes between calls, with a different host name for each instance? */
export const isServerless = (): boolean => SERVERLESS.some((name) => env(name));
