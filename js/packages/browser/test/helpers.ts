// What the client's tests share: a fake Fita, a console that keeps what was written and a client connected to
// both.
import type { Request as Sent, SendResult } from '../../shared/src/transport.ts';
import { createClient } from '../src/client.ts';
import type { Fita, Options } from '../src/types.ts';

export const PUB = 'fita_br_pub_test1234567890';
export const HOST = 'https://in-br.fita.sh';

export type Body = Record<string, any>;

export class FakeFita {
	sent: Sent[] = [];
	/** The questions asked, for the flags and the settings. */
	asked: { url: string; body: Body | undefined }[] = [];
	written: { method: string; args: unknown[] }[] = [];
	flags: unknown = { 'new-checkout': { variant: 'on', value: 'true' } };
	settings: unknown = {};
	answer: (request: Sent) => SendResult | Promise<SendResult> = () => ({ ok: true });
	/** The answer to a question, in place of the default one. */
	reply: ((url: string) => Promise<Response>) | undefined;

	readonly console: Console = Object.fromEntries(
		['debug', 'log', 'info', 'warn', 'error'].map((method) => [
			method,
			(...args: unknown[]) => void this.written.push({ method, args })
		])
	) as unknown as Console;

	readonly fetch: typeof fetch = (async (url: string, init?: RequestInit) => {
		const body = init?.body ? (JSON.parse(init.body as string) as Body) : undefined;
		this.asked.push({ url, body });
		if (this.reply) return this.reply(url);
		const answer = url.includes('/v1/flags') ? { flags: this.flags } : this.settings;
		return new Response(JSON.stringify(answer));
	}) as unknown as typeof fetch;

	start(o: Partial<Options> = {}): Fita {
		const client = createClient({
			console: this.console,
			fetch: this.fetch,
			transport: async (request) => {
				this.sent.push(request);
				return this.answer(request);
			}
		});
		client.init({ key: PUB, ...o });
		return client;
	}

	list(path: string): Body[] {
		return this.sent
			.filter((r) => r.url === `${HOST}${path}`)
			.flatMap((r) => JSON.parse(r.body) as Body[]);
	}
	logs = (): Body[] => this.list('/v1/logs');
	events = (type?: string): Body[] =>
		this.list('/v1/events').filter((e) => type === undefined || e['type'] === type);
	errors = (): Body[] =>
		this.sent
			.filter((r) => r.url === `${HOST}/api/1/envelope/`)
			.map((r) => JSON.parse(r.body.split('\n')[2]!) as Body);
	/** What the SDK warned on the console, without what the site wrote. */
	warnings = (): string[] =>
		this.written
			.filter(({ method, args }) => method === 'warn' && args[0] === '[fita]')
			.map(({ args }) => String(args[1]));
	/** Everything that was sent, in a single text. */
	everything = (): string => this.sent.map((r) => r.body).join('\n');
}

export const boom = (): never => {
	throw new Error('cannot be read');
};

/** An object from the site in which `name` throws when read. */
export const broken = (name: string, rest: object = {}): Record<string, unknown> =>
	Object.defineProperty({ ...rest }, name, { enumerable: true, get: boom });

/** A `Proxy` that throws on any read, even on `instanceof`. */
export function dead(): object {
	const { proxy, revoke } = Proxy.revocable({}, {});
	revoke();
	return proxy;
}

export function openPage(url = 'https://shop.example/cart'): void {
	(window as unknown as { happyDOM: { setURL(url: string): void } }).happyDOM.setURL(url);
	localStorage.clear();
	document.body.innerHTML = '';
}

export const settled = (ms = 10): Promise<void> =>
	new Promise((resolve) => setTimeout(resolve, ms));
