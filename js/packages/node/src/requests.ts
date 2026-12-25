/**
 * The duration of each request the app receives, as `http.server.request.duration` (OpenTelemetry), through Node's
 * own diagnostics channel: without touching `http` or the framework, and without depending on the order in which the
 * app loads them. The throughput comes from the same metric (how many durations arrived).
 *
 * **The address never becomes a label**, only the route (`/orders/:id`): the address has the id of each order, would
 * make one series per request and would take to Fita what the user typed in it. Express gives the route in the
 * request itself, and the template of where the router is mounted is read from the router; Next leaves the route it
 * matched on the request; Fastify, Koa and Hono, through each one's integration; with no route, the label doesn't go.
 */

import { subscribe, unsubscribe } from 'node:diagnostics_channel';

import { frameworkRoute, ROUTE } from '../../shared/src/route.ts';
import { isIgnoredPath, isStaticAsset } from '../../shared/src/routine.ts';
import { attempt } from '../../shared/src/safe.ts';
import { requestLabels } from './metrics.ts';
import type { Recorder } from './runtime.ts';

const START = 'http.server.request.start';

type Request = {
	method?: unknown;
	url?: unknown;
	originalUrl?: unknown;
	app?: unknown;
	route?: { path?: unknown } | undefined;
	[ROUTE]?: unknown;
};
type Response = {
	statusCode?: unknown;
	headersSent?: unknown;
	once(event: 'close', listener: () => void): unknown;
};

/** Notes the route of a Node request (`IncomingMessage`). Never throws. */
export function setRoute(request: unknown, route: unknown): void {
	try {
		if (request && typeof request === 'object' && typeof route === 'string' && route)
			(request as Request)[ROUTE] = route;
	} catch {
		// frozen request: it goes without the route
	}
}

// ----- Express -----
//
// `route.path` is the template of the last router, and what comes before it (`app.use('/u/:email', routes)`) Express
// only gives in the request already filled in, with the email of whoever made it. Its template is in the router: we
// look there for where the route lives, only reading. When it can't be known (a router mounted by expression, or a
// version of Express that doesn't keep it), that part doesn't go.

type Layer = {
	route?: unknown;
	handle?: { stack?: unknown };
	/** The template, in router 2.3 (Express 5.3) and later. */
	rawPath?: unknown;
	/** The template's expression and the parameter names, in Express 4. */
	regexp?: unknown;
	keys?: unknown;
};
type App = {
	_router?: { stack?: unknown };
	router?: { stack?: unknown };
	parent?: App;
	mountpath?: unknown;
};

const MAX_DEPTH = 10;
const END = '\\/?(?=\\/|$)';

/** The template that became an expression in Express 4, if it only has text and `:name`. */
function fromRegExp(regexp: unknown, keys: unknown): string | undefined {
	if (!(regexp instanceof RegExp) || !Array.isArray(keys)) return undefined;
	if ((regexp as { fast_slash?: unknown }).fast_slash) return '/';
	const { source } = regexp;
	if (!source.startsWith('^') || !source.endsWith(END)) return undefined;
	const names = (keys as { name?: unknown }[]).map((key) => key?.name);
	let i = 0;
	const path = source.slice(1, -END.length).replace(/\(\?:\\\/\(\[\^\\?\/\]\+\?\)\)/g, () => {
		const name = names[i++];
		return typeof name === 'string' ? `\\/:${name}` : '(';
	});
	// something of an expression is left (a group, a dot with no backslash): it isn't a simple template
	if (i !== names.length || !/^(?:[\w~%@:-]|\\[/.])*$/.test(path)) return undefined;
	return path.replace(/\\(.)/g, '$1');
}

/** The templates a layer is mounted at, without the trailing slash. */
function mountsOf(layer: Layer): string[] {
	const paths = Array.isArray(layer.rawPath)
		? layer.rawPath
		: [layer.rawPath ?? fromRegExp(layer.regexp, layer.keys)];
	return paths
		.filter((path): path is string => typeof path === 'string')
		.map((path) => path.replace(/\/+$/, ''));
}

/** The templates of what comes before the route, for each place it sits under these layers. */
function prefixes(stack: unknown, route: unknown, depth = 0): string[] {
	if (!Array.isArray(stack) || depth > MAX_DEPTH) return [];
	return (stack as Layer[]).flatMap((layer) => {
		if (layer?.route === route) return [''];
		const inner = prefixes(layer?.handle?.stack, route, depth + 1);
		if (inner.length === 0) return [];
		return mountsOf(layer).flatMap((mount) => inner.map((rest) => mount + rest));
	});
}

/** The template of the path to the app the route is in: an app mounted in another knows its own. */
function appPrefix(app: App, depth = 0): string | undefined {
	if (!app.parent || depth > MAX_DEPTH) return '';
	const above = appPrefix(app.parent, depth + 1);
	return above === undefined || typeof app.mountpath !== 'string'
		? undefined
		: above + app.mountpath.replace(/\/+$/, '');
}

/** Does the filled-in path start with this template, piece by piece? */
function fits(template: string, path: string): boolean {
	const got = path.toLowerCase().split('/');
	return template
		.toLowerCase()
		.split('/')
		.every((part, i) => (part.startsWith(':') ? !!got[i] : part === got[i]));
}

/** The template of where the route's router is mounted, or `undefined` when it can't be known. */
function mountOf(request: Request): string | undefined {
	const app = request.app as App | undefined;
	if (!app) return undefined;
	const url = typeof request.originalUrl === 'string' ? request.originalUrl : '';
	const path = url.split(/[?#]/)[0]!;
	const start = appPrefix(app);
	if (start === undefined) return undefined;
	// in Express 4, reading `app.router` throws
	const stack = (app._router ?? app.router)?.stack;
	return prefixes(stack, request.route)
		.map((rest) => start + rest)
		.find((template) => fits(template, path));
}

/**
 * The template of the route a Node request (or Express's) went to (`/u/:email/orders/:id`), or `undefined` when it
 * can't be known. It is what errors carry, never the filled-in address. Never throws.
 */
export const routeOfRequest = (request: unknown): string | undefined =>
	request && typeof request === 'object'
		? attempt(() => routeOf(request as Request), undefined)
		: undefined;

function routeOf(request: Request): string | undefined {
	const given = frameworkRoute(request);
	if (given) return given;
	const path = request.route?.path;
	if (typeof path !== 'string') return undefined;
	let mount = '';
	try {
		mount = mountOf(request) ?? '';
	} catch {
		// another router format: only the route's template goes
	}
	return mount && path === '/' ? mount : mount + path;
}

/**
 * Measures requests until `stop`, except those to the paths in `ignored` (the health probe, contract/routine.json)
 * and, with `skipStatic`, a GET to a static file (contract/static-assets.json).
 */
export function watchRequests(
	record: Recorder,
	ignored: readonly string[] = [],
	skipStatic = true
): { stop(): void } {
	const onStart = (message: unknown): void => {
		try {
			const { request, response } = message as { request: Request; response: Response };
			if (isIgnoredPath(request.url, ignored)) return;
			if (skipStatic && isStaticAsset(request.method, request.url)) return;
			const started = performance.now();
			// `close` always comes, with the whole response or with the client giving up halfway
			response.once('close', () => {
				try {
					const status = response.headersSent ? response.statusCode : undefined;
					record(
						'http.server.request.duration',
						(performance.now() - started) / 1000,
						requestLabels(request.method, routeOf(request), status),
						{ type: 'histogram', unit: 's' }
					);
				} catch {
					// the measurement never reaches the app
				}
			});
		} catch {
			// another message format, in another version of Node: no measurement
		}
	};
	subscribe(START, onStart);
	return { stop: () => void unsubscribe(START, onStart) };
}
