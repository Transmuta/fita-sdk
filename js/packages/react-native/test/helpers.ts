// What the device tests share: a fake native module, with the disk in memory and Fita on the other side. Like
// the real one, it only sends after `startNative`, which says where requests may go.
import { randomBytes } from 'node:crypto';

import { createClient } from '../src/client.ts';
import type { NativeFita, NativeResponse } from '../src/native.ts';
import type { Fita, Options } from '../src/types.ts';

export const PUB = 'fita_br_pub_test1234567890';
export const HOST = 'https://in-br.fita.sh';

export type Body = Record<string, any>;
type Request = { path: string; headers: Record<string, string>; body: string };
type Handler = (error: unknown, isFatal?: boolean) => void;

export class Phone {
	disk: Map<string, string> = new Map();
	sent: Request[] = [];
	warnings: string[] = [];
	/** What JavaScript told the native side, except for the disk and the requests. */
	told: [string, ...unknown[]][] = [];
	flags: unknown = { 'new-checkout': { variant: 'on', value: '' } };
	info: Record<string, unknown> | undefined = { app: 'com.shop.app', version: '2.14.1' };
	answer: (request: Request) => NativeResponse | Promise<NativeResponse> = () => ({ status: 202 });
	appState: string = 'active';
	handler: Handler | undefined;
	unhandled: ((id: number, rejection: unknown) => void) | undefined;
	globals: Record<string, unknown>;
	private allowedHost: string | undefined;
	private listeners: ((state: string) => void)[] = [];

	constructor() {
		this.globals = {
			ErrorUtils: {
				getGlobalHandler: () => this.handler,
				setGlobalHandler: (handler: Handler) => (this.handler = handler)
			},
			HermesInternal: {
				enablePromiseRejectionTracker: (o: { onUnhandled: Phone['unhandled'] }) =>
					(this.unhandled = o.onUnhandled)
			}
		};
	}

	readonly native: NativeFita = {
		read: (name) => this.disk.get(name) ?? null,
		write: (name, text) => (this.disk.set(name, text), true),
		remove: (name) => (this.disk.delete(name), true),
		info: () => JSON.stringify(this.info),
		random: (bytes) => randomBytes(bytes).toString('hex'),
		startNative: (options) => {
			const { host, ...rest } = JSON.parse(options) as Body;
			this.allowedHost = host as string;
			this.told.push(['startNative', rest]);
			return true;
		},
		identify: (id) => void this.told.push(['identify', id]),
		setContext: (context) => void this.told.push(['setContext', JSON.parse(context)]),
		close: () => void this.told.push(['close']),
		send: async (url, headers, body) => {
			if (!this.allowedHost || !url.startsWith(`${this.allowedHost}/`)) return '{"status":0}';
			const path = url.slice(this.allowedHost.length);
			const request = { path, headers: JSON.parse(headers) as Record<string, string>, body };
			this.sent.push(request);
			const answer = await this.answer(request);
			if (path === '/v1/flags' && answer.status === 202)
				return JSON.stringify({ status: 200, body: JSON.stringify({ flags: this.flags }) });
			return JSON.stringify(answer);
		}
	};

	readonly console: Console = Object.fromEntries(
		['debug', 'log', 'info', 'warn', 'error'].map((method) => [
			method,
			(...args: unknown[]) => {
				if (method === 'warn' || method === 'error')
					this.warnings.push(args.map((a) => (typeof a === 'string' ? a : typeof a)).join(' '));
			}
		])
	) as unknown as Console;

	start(o: Partial<Options> = {}, native: NativeFita = this.native): Fita {
		const client = createClient({
			native,
			console: this.console,
			global: this.globals,
			appState: {
				currentState: this.appState,
				addEventListener: (_type, listener) => {
					this.listeners.push(listener);
					return { remove: () => void (this.listeners = []) };
				}
			}
		});
		client.init({ key: PUB, ...o });
		return client;
	}

	/** The app changes state: `background`, `inactive` or `active`. */
	goes(state: string): void {
		for (const listener of this.listeners) listener(state);
	}

	private list(path: string): Body[] {
		return this.sent.filter((r) => r.path === path).flatMap((r) => JSON.parse(r.body) as Body[]);
	}
	logs = (): Body[] => this.list('/v1/logs');
	events = (type?: string): Body[] =>
		this.list('/v1/events').filter((e) => type === undefined || e['type'] === type);
	asks = (): Body[] => this.list('/v1/flags');
	errors = (): Body[] =>
		this.sent
			.filter((r) => r.path === '/api/1/envelope/')
			.map((r) => JSON.parse(r.body.split('\n')[2]!) as Body);
	everything = (): string => this.sent.map((r) => r.body).join('\n');
}

export const boom = (): never => {
	throw new Error('cannot be read');
};

/** An object from the app in which `name` throws when read. */
export const broken = (name: string, rest: object = {}): Record<string, unknown> =>
	Object.defineProperty({ ...rest }, name, { enumerable: true, get: boom });

export const settled = (ms = 10): Promise<void> =>
	new Promise((resolve) => setTimeout(resolve, ms));
