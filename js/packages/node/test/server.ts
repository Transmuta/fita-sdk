// A fake ingestion server, on the machine itself: it keeps what arrives and answers like Fita.
import { createServer, type IncomingMessage } from 'node:http';
import { gunzipSync } from 'node:zlib';

export type Received = {
	method: string;
	path: string;
	headers: IncomingMessage['headers'];
	body: string;
};

export type FakeIngest = {
	url: string;
	received: Received[];
	rules: unknown[];
	/** The `schema` of the rules' body; `undefined`, without the field (a Fita from before it). */
	schema: unknown;
	etag: string;
	status: Partial<Record<string, number>>;
	close: () => Promise<void>;
	waitFor: (path: string, count?: number, timeoutMs?: number) => Promise<Received[]>;
};

export async function fakeIngest(): Promise<FakeIngest> {
	const state = {
		received: [] as Received[],
		rules: [] as unknown[],
		schema: undefined as unknown,
		etag: '"v1"',
		status: {} as Partial<Record<string, number>>
	};
	const server = createServer((req, res) => {
		const chunks: Buffer[] = [];
		req.on('data', (c: Buffer) => chunks.push(c));
		req.on('end', () => {
			let raw = Buffer.concat(chunks);
			if (req.headers['content-encoding'] === 'gzip') raw = gunzipSync(raw);
			const path = (req.url ?? '').split('?')[0]!;
			state.received.push({
				method: req.method ?? '',
				path,
				headers: req.headers,
				body: raw.toString('utf8')
			});
			const forced = state.status[path];
			// Fita silent: receives and doesn't answer
			if (forced === -1) return;
			if (forced) {
				res.writeHead(forced, { 'content-type': 'application/json' });
				res.end(JSON.stringify({ error: { code: 'forced', message: 'test' } }));
				return;
			}
			if (path === '/v1/flags/rules') {
				if (req.headers['if-none-match'] === state.etag) {
					res.writeHead(304);
					res.end();
					return;
				}
				res.writeHead(200, { 'content-type': 'application/json', etag: state.etag });
				res.end(
					JSON.stringify(
						state.schema === undefined
							? { flags: state.rules }
							: { schema: state.schema, flags: state.rules }
					)
				);
				return;
			}
			if (path.startsWith('/api/')) {
				res.writeHead(200, { 'content-type': 'application/json' });
				res.end('{"id":"x"}');
				return;
			}
			res.writeHead(202, { 'content-type': 'application/json' });
			res.end('{}');
		});
	});
	await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
	const address = server.address();
	const port = typeof address === 'object' && address ? address.port : 0;

	return {
		url: `http://127.0.0.1:${port}`,
		get received() {
			return state.received;
		},
		get rules() {
			return state.rules;
		},
		set rules(value) {
			state.rules = value;
		},
		get schema() {
			return state.schema;
		},
		set schema(value) {
			state.schema = value;
		},
		get etag() {
			return state.etag;
		},
		set etag(value) {
			state.etag = value;
		},
		get status() {
			return state.status;
		},
		close: () =>
			new Promise((resolve) => {
				server.close(() => resolve());
				// a connection the SDK opened and didn't use (close came first) would hold the server
				server.closeAllConnections();
			}),
		async waitFor(path, count = 1, timeoutMs = 3000) {
			const until = Date.now() + timeoutMs;
			for (;;) {
				const got = state.received.filter((r) => r.path === path);
				if (got.length >= count) return got;
				if (Date.now() > until) throw new Error(`expected ${count} on ${path}, got ${got.length}`);
				await new Promise((r) => setTimeout(r, 10));
			}
		}
	};
}
