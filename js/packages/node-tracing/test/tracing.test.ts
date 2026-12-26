// Tracing in a real process, with the real OpenTelemetry, sending to a fake ingestion on the machine itself.
import { spawn } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { afterEach, beforeEach, describe, expect, test } from 'vitest';

import { fakeIngest, type FakeIngest } from '../../node/test/server.ts';

const app = fileURLToPath(new URL('./fixtures/app.mjs', import.meta.url));
const ownApp = fileURLToPath(new URL('./fixtures/own-app.mjs', import.meta.url));
const sampleApp = fileURLToPath(new URL('./fixtures/sample.mjs', import.meta.url));
const namesApp = fileURLToPath(new URL('./fixtures/names.mjs', import.meta.url));
const pgApp = fileURLToPath(new URL('./fixtures/pg.mjs', import.meta.url));
const routineApp = fileURLToPath(new URL('./fixtures/routine.mjs', import.meta.url));
const liveApp = fileURLToPath(new URL('./fixtures/live-binding.mjs', import.meta.url));
const routeApp = fileURLToPath(new URL('./fixtures/route.mjs', import.meta.url));
const targetsApp = fileURLToPath(new URL('./fixtures/targets.mjs', import.meta.url));
const register = fileURLToPath(new URL('../dist/register.js', import.meta.url));

type Attr = { key: string; value: Record<string, unknown> };
type OtlpSpan = {
	traceId: string;
	spanId: string;
	kind: number;
	name: string;
	attributes: Attr[];
	events: { name: string }[];
	status: { code: number; message?: string };
};

let ingest: FakeIngest;
beforeEach(async () => {
	ingest = await fakeIngest();
	ingest.rules = [
		{
			key: 'new-checkout',
			kind: 'toggle',
			variants: [
				{ key: 'off', value: 'false' },
				{ key: 'on', value: 'true' }
			],
			fallback: 'off',
			on: true,
			rules: [{ who: { kind: 'everyone' }, percent: 100, split: { on: 100 } }],
			rest: 'off'
		}
	];
});
afterEach(async () => ingest.close());

function run(
	args: string[],
	extra: Record<string, string> = {}
): Promise<{ code: number | null; stdout: string; stderr: string }> {
	return new Promise((resolve) => {
		const env = {
			...Object.fromEntries(Object.entries(process.env).filter(([k]) => !k.startsWith('FITA_'))),
			...extra
		};
		const child = spawn(process.execPath, [...args, ingest.url], { env });
		let stdout = '';
		let stderr = '';
		child.stdout.on('data', (d: Buffer) => (stdout += d.toString()));
		child.stderr.on('data', (d: Buffer) => (stderr += d.toString()));
		child.on('exit', (code) => resolve({ code, stdout, stderr }));
	});
}

const attr = (s: OtlpSpan, key: string) => {
	const v = s.attributes.find((a) => a.key === key)?.value;
	return v ? Object.values(v)[0] : undefined;
};

async function receivedSpans(): Promise<OtlpSpan[]> {
	const bodies = (await ingest.waitFor('/v1/traces')).map((r) => JSON.parse(r.body));
	return bodies
		.flatMap((b) => b.resourceSpans)
		.flatMap((r) => r.scopeSpans.flatMap((s: { spans: OtlpSpan[] }) => s.spans));
}

describe('real tracing', () => {
	test("the app's own modules are not wrapped: an export the module reassigns stays live (SvelteKit's hooks)", async () => {
		const result = await run(['--import', register, liveApp]);
		expect(result.stderr).toBe('');
		expect(result.stdout.trim()).toBe('true');
	}, 20_000);

	test('contract: the span name, the event name and the status message go out redacted', async () => {
		const { names } = JSON.parse(
			readFileSync(new URL('../../../../contract/traces.json', import.meta.url), 'utf8')
		) as { names: { name: string; input: string; expected: string }[] };
		expect(names.length).toBeGreaterThan(3);
		const inputs = JSON.stringify(names.map((c) => c.input));
		expect((await run(['--import', register, namesApp, inputs])).stderr).toBe('');
		const got = (await receivedSpans()).map((s) => [
			s.name,
			s.events.map((e) => e.name).join(),
			s.status.message
		]);
		expect(got).toEqual(names.map(({ expected }) => [expected, expected, expected]));
		// starts a Node with the whole OpenTelemetry: 3 s, and more on a busy machine
	}, 20_000);

	test('the request becomes a trace, with the flag, the user, the log and the error linked, and the SDK does not trace itself', async () => {
		const result = await run(['--import', register, app]);
		expect(result.stderr).toBe('');
		expect(result.code).toBe(0);
		expect(result.stdout.trim()).toBe('true');

		const bodies = (await ingest.waitFor('/v1/traces')).map((r) => JSON.parse(r.body));
		const resources = bodies.flatMap((b) => b.resourceSpans);
		const spans: OtlpSpan[] = resources.flatMap((r) =>
			r.scopeSpans.flatMap((s: { spans: OtlpSpan[] }) => s.spans)
		);
		const resource = resources[0].resource.attributes as Attr[];
		expect(resource.find((a) => a.key === 'service.name')?.value).toEqual({
			stringValue: 'traced-app'
		});

		// the span of the incoming request: SERVER (2 in OTLP), with the variant and the user
		const server = spans.find((s) => s.kind === 2);
		expect(server, JSON.stringify(spans.map((s) => [s.kind, s.name]))).toBeDefined();
		expect(attr(server!, 'flag.new-checkout')).toBe('on');
		expect(attr(server!, 'enduser.id')).toBe('u1');
		expect(server!.status.code).toBe(2);

		// the outgoing call: CLIENT (3), with the secret in the address hidden
		const client = spans.find((s) => s.kind === 3);
		expect(JSON.stringify(client)).toContain('token=[redacted]');
		expect(JSON.stringify(spans)).not.toContain('secret123');

		// no span for the SDK's own requests to the ingestion
		const port = new URL(ingest.url).port;
		expect(spans.filter((s) => JSON.stringify(s.attributes).includes(port))).toEqual([]);

		// the log and the error carry the same trace
		const [line] = JSON.parse((await ingest.waitFor('/v1/logs'))[0]!.body) as Record<
			string,
			unknown
		>[];
		expect(line).toMatchObject({ message: 'inside the request', trace_id: server!.traceId });
		const event = JSON.parse((await ingest.waitFor('/api/1/envelope/'))[0]!.body.split('\n')[2]!);
		expect(event.contexts.trace.trace_id).toBe(server!.traceId);
	}, 30_000);

	test('the traceparent goes only to the targets, in fetch and in http; every call is a span all the same', async () => {
		const parent = expect.stringMatching(/^00-[0-9a-f]{32}-[0-9a-f]{16}-01$/) as unknown;
		const result = await run(['--import', register, targetsApp]);
		expect(result.stderr).toBe('');
		expect(JSON.parse(result.stdout)).toEqual([parent, parent, 'none', 'none']);
		expect((await receivedSpans()).filter((s) => s.kind === 3)).toHaveLength(4);
	}, 30_000);

	test('without targets, it goes nowhere; the environment variable names them', async () => {
		const [none, all] = await Promise.all([
			run(['--import', register, targetsApp], { FITA_TRACE_PROPAGATION_TARGETS: 'other.example' }),
			run(['--import', register, targetsApp], { FITA_TRACE_PROPAGATION_TARGETS: '*' })
		]);
		expect(JSON.parse(none.stdout)).toEqual(['none', 'none', 'none', 'none']);
		expect(JSON.parse(all.stdout)).not.toContain('none');
	}, 30_000);

	test("the request's span carries the route the framework left on the request, never the filled-in path", async () => {
		const result = await run(['--import', register, routeApp], { FITA_SAMPLE_RATE: '1' });
		expect(result.stderr).toBe('');
		expect(result.stdout.trim()).toBe('true');
		const servers = (await receivedSpans()).filter((s) => s.kind === 2);
		expect(
			servers
				.map((s) => [attr(s, 'url.path') ?? attr(s, 'http.target'), attr(s, 'http.route')])
				.sort()
		).toEqual([
			['/orders/7', '/orders/:id'],
			['/plain', undefined],
			['/shop/88231', '/shop/[item]']
		]);
	}, 30_000);

	test("in the app's own OpenTelemetry, fitaSpanProcessor sends the spans linked to the flag, the user and the log", async () => {
		const result = await run([ownApp]);
		expect(result.code).toBe(0);
		expect(result.stdout.trim()).toBe('true');
		// startTracing, called by mistake, didn't turn on a second OpenTelemetry: it only warned
		expect(result.stderr).toContain('[fita] the app already has an OpenTelemetry on');

		const spans = await receivedSpans();
		const server = spans.find((s) => s.name === 'POST /order');
		expect(server, JSON.stringify(spans.map((s) => s.name))).toBeDefined();
		expect(attr(server!, 'flag.new-checkout')).toBe('on');
		expect(attr(server!, 'enduser.id')).toBe('u2');
		expect(spans).toHaveLength(1);

		const [line] = JSON.parse((await ingest.waitFor('/v1/logs'))[0]!.body) as Record<
			string,
			unknown
		>[];
		expect(line).toMatchObject({
			message: "in the app's OpenTelemetry",
			trace_id: server!.traceId
		});
	}, 30_000);

	test('with sampleRate 0, the request with an error arrives whole, and the one without an error does not arrive', async () => {
		const result = await run(['--import', register, sampleApp]);
		expect(result.stderr).toBe('');
		expect(result.code).toBe(0);
		expect(result.stdout.trim()).toBe('true');
		const spans = await receivedSpans();
		const traces = new Set(spans.map((s) => s.traceId));
		expect(traces.size, JSON.stringify(spans.map((s) => s.name))).toBe(1);
		const paths = spans.map((s) => attr(s, 'url.path') ?? attr(s, 'http.target'));
		expect(paths).toContain('/error');
		expect(paths).toContain('/dependency');
		expect(paths).not.toContain('/ok');
		// the entry with an error, the call that made it and the call to the dependency, with its entry
		expect(spans.filter((s) => s.kind === 2)).toHaveLength(2);
		expect(spans.filter((s) => s.kind === 3)).toHaveLength(2);
		expect(spans.find((s) => s.kind === 2 && attr(s, 'url.path') === '/error')?.status.code).toBe(
			2
		);
	}, 30_000);

	test("the health probe, the metrics scrape and the app's own path don't become traces, nor what they call", async () => {
		const result = await run(['--import', register, routineApp]);
		expect(result.stderr).toBe('');
		expect(result.code).toBe(0);
		expect(result.stdout.trim()).toBe('true');
		const spans = await receivedSpans();
		// the requests the app received: only /ok. The probe's, and the /dependency call it made (which came back
		// to this process continuing its trace), are left out. The script's own calls are the caller's, and go.
		const served = spans
			.filter((s) => s.kind === 2)
			.map((s) => attr(s, 'url.path') ?? attr(s, 'http.target'));
		expect(served, JSON.stringify(spans.map((s) => s.name))).toEqual(['/ok']);
		const called = spans.filter((s) => s.kind === 3).map((s) => attr(s, 'url.path'));
		expect(called).not.toContain('/dependency');
	}, 30_000);

	test('FITA_TRACE_ROUTINE=true keeps the routine traces', async () => {
		const result = await run(['--import', register, routineApp], { FITA_TRACE_ROUTINE: 'true' });
		expect(result.code).toBe(0);
		const spans = await receivedSpans();
		const paths = spans.map((s) => attr(s, 'url.path') ?? attr(s, 'http.target'));
		for (const path of ['/healthz', '/dependency', '/saude', '/metrics', '/ok'])
			expect(paths).toContain(path);
	}, 30_000);

	test('with no list, the Postgres instrumentation installed in the app turns on by itself', async () => {
		const result = await run(['--import', register, pgApp]);
		expect(result.stderr).toBe('');
		expect(result.code).toBe(0);
		const spans = await receivedSpans();
		const connect = spans.find((s) => s.name === 'pg.connect');
		expect(connect, JSON.stringify(spans.map((s) => s.name))).toBeDefined();
		expect(connect!.status.code).toBe(2);
		const server = spans.find((s) => s.kind === 2);
		expect(connect!.traceId).toBe(server!.traceId);
	}, 30_000);
});
