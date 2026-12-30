// The frameworks' own types, as an app sees them, for the type tests (`*.types.ts` next to each package's tests, which
// `pnpm check` compiles): SvelteKit 3.5, Next 16.5, Nitro 2 with h3 1 and Nuxt 4, copied from their declarations and
// trimmed to what the hooks touch. The frameworks themselves are not dependencies of the packages: when one of them
// changes the shape of a hook, this file follows it, and the test shows whether Fita's hooks still fit.

// ----- SvelteKit 3.5 (`@sveltejs/kit/types/index.d.ts`, and the ambient `App` namespace) -----

declare namespace App {
	interface Error {
		status: number;
		message: string;
	}
	// eslint-disable-next-line @typescript-eslint/no-empty-object-type
	interface Locals {}
	// eslint-disable-next-line @typescript-eslint/no-empty-object-type
	interface Platform {}
}

declare module '@sveltejs/kit' {
	type AppRouteId = '/' | '/orders/[id]' | null;
	export interface NavigationEvent {
		params: Record<string, string>;
		route: { id: AppRouteId };
		url: URL;
	}
	export interface RequestEvent {
		readonly cookies: { get(name: string): string | undefined };
		readonly fetch: typeof fetch;
		readonly getClientAddress: () => string;
		readonly locals: App.Locals;
		readonly params: Record<string, string>;
		readonly platform: Readonly<App.Platform> | undefined;
		readonly request: Request;
		readonly route: { id: AppRouteId };
		readonly setHeaders: (headers: Record<string, string>) => void;
		readonly url: URL;
		readonly isDataRequest: boolean;
		readonly isSubRequest: boolean;
	}
	export interface ResolveOptions {
		transformPageChunk?: (input: { html: string; done: boolean }) => string | undefined;
	}
}

declare module '@sveltejs/kit/hooks' {
	import type { NavigationEvent, RequestEvent, ResolveOptions } from '@sveltejs/kit';
	type MaybePromise<T> = T | Promise<T>;
	type Issue = { message: string };
	export type Handle = (input: {
		event: RequestEvent;
		resolve: (event: RequestEvent, opts?: ResolveOptions) => Promise<Response>;
	}) => MaybePromise<Response>;
	type CaughtErrorMap = {
		app: App.Error;
		framework: { status: number; message: string };
		unknown: unknown;
	};
	type ValidationCaughtError = {
		kind: 'validation';
		error: { status: number; message: string };
		issues: Issue[];
		remote?: { name?: string; file?: string };
	};
	export type CaughtError =
		| {
				[Kind in keyof CaughtErrorMap]: {
					kind: Kind;
					error: CaughtErrorMap[Kind];
					issues?: undefined;
					remote?: undefined;
				};
		  }[keyof CaughtErrorMap]
		| ValidationCaughtError;
	export type ClientCaughtError = Exclude<CaughtError, { kind: 'validation' }>;
	type AppErrorWithOptionalDefaults = Omit<App.Error, 'status' | 'message'> & {
		status?: App.Error['status'];
		message?: App.Error['message'];
	};
	type VoidIfNoRequiredAppErrorProperties = { status: number; message: string } extends App.Error
		? void
		: never;
	export type HandleServerError = (
		input: CaughtError & { event: RequestEvent }
	) => MaybePromise<AppErrorWithOptionalDefaults | VoidIfNoRequiredAppErrorProperties>;
	export type HandleClientError = (
		input: ClientCaughtError & { event: NavigationEvent }
	) => MaybePromise<AppErrorWithOptionalDefaults | VoidIfNoRequiredAppErrorProperties>;
	export function sequence(...handlers: Handle[]): Handle;
}

// ----- Next 16.5 (`next/dist/server/instrumentation/types.d.ts`) -----

declare module 'next' {
	type RequestErrorContext = {
		routerKind: 'Pages Router' | 'App Router';
		routePath: string;
		routeType: 'render' | 'route' | 'action' | 'proxy';
		renderSource?:
			'react-server-components' | 'react-server-components-payload' | 'server-rendering';
		revalidateReason: 'on-demand' | 'stale' | undefined;
	};
	type InstrumentationOnRequestError = (
		error: unknown,
		errorRequest: Readonly<{
			path: string;
			method: string;
			headers: NodeJS.Dict<string | string[]>;
		}>,
		errorContext: Readonly<RequestErrorContext>
	) => void | Promise<void>;
	export namespace Instrumentation {
		type onRequestError = InstrumentationOnRequestError;
	}
}

// ----- Nitro 2.14 (`nitropack`) with h3 1.15 and hookable 5, and Nuxt 4.7's `NuxtApp` -----

declare module 'nitropack' {
	import type { IncomingMessage, ServerResponse } from 'node:http';
	type HTTPMethod = 'GET' | 'HEAD' | 'POST' | 'PUT' | 'DELETE' | 'PATCH' | 'OPTIONS';
	interface H3EventContext extends Record<string, any> {
		params?: Record<string, string>;
		matchedRoute?: { path: string };
	}
	export class H3Event {
		'__is_event__': boolean;
		node: { req: IncomingMessage; res: ServerResponse };
		context: H3EventContext;
		_handled: boolean;
		constructor(req: IncomingMessage, res: ServerResponse);
		get method(): HTTPMethod;
		get path(): string;
		get headers(): Headers;
		get req(): IncomingMessage & { originalUrl?: string };
	}
	interface EventHandler {
		__is_handler__?: true;
		(event: H3Event): any;
	}
	interface App {
		stack: unknown[];
		handler: EventHandler;
		readonly websocket: Record<string, unknown>;
	}
	interface NitroRuntimeHooks {
		error: (error: Error, context: { event?: H3Event; tags?: string[] }) => void;
		beforeResponse: (event: H3Event, response: { body?: unknown }) => void;
		close: () => void;
	}
	interface Hookable<HooksT> {
		hook<NameT extends keyof HooksT & string>(
			name: NameT,
			function_: HooksT[NameT],
			options?: { allowDeprecated?: boolean }
		): () => void;
	}
	export interface NitroApp {
		h3App: App;
		hooks: Hookable<NitroRuntimeHooks>;
		captureError: (error: Error, context: { event?: H3Event }) => void;
	}
	export function defineNitroPlugin(plugin: (nitro: NitroApp) => void): (nitro: NitroApp) => void;
}

declare module '#app' {
	import type { H3Event } from 'nitropack';
	type RouteLocation = { path: string; matched: { path: string }[] };
	interface RuntimeNuxtHooks {
		'app:error': (err: unknown) => void | Promise<void>;
		'app:rendered': (ctx: { renderResult: unknown }) => void | Promise<void>;
		'vue:error': (err: unknown, target: unknown, info: string) => void | Promise<void>;
	}
	export interface NuxtApp {
		hook<NameT extends keyof RuntimeNuxtHooks>(
			name: NameT,
			function_: RuntimeNuxtHooks[NameT]
		): () => void;
		ssrContext?: { event: H3Event; url: string };
		$router: {
			currentRoute: { value: RouteLocation };
			afterEach(guard: (to: RouteLocation, from: RouteLocation) => void): () => void;
		};
	}
	export function defineNuxtPlugin(plugin: (nuxtApp: NuxtApp) => void): unknown;
}
