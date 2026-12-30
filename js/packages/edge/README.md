# @fita-sh/edge

The edge SDK for [Fita](https://fita.sh), an observability platform that keeps logs, errors, traces, metrics, product analytics and feature flags in one place. For runtimes that only have `fetch`: Cloudflare Workers, Vercel Edge Functions, Deno Deploy and Bun. No dependencies and no Node APIs.

## Install

```sh
npm install @fita-sh/edge@~0.2.0
```

## Cloudflare Workers

Keep the project's secret key as a secret (`wrangler secret put FITA_KEY`) and wrap the worker with `withFita`:

```js
import { fita, withFita } from '@fita-sh/edge';

export default withFita((env) => ({ key: env.FITA_KEY, service: 'checkout-worker' }), {
	async fetch(request, env, ctx) {
		// the id from your own authentication (a verified session or token), never a header the client can set
		const session = await verifySession(request, env);
		const sdk = fita.withExecutionContext(ctx);
		const user = session ? sdk.forUser(session.userId) : sdk;
		if (user.flag('free-shipping', false)) applyFreeShipping();
		user.info('order paid', { order: 88231 });
		return new Response('ok');
	}
});
```

`withFita` starts the SDK on the first request, with the options from `env`, and at the end of every `fetch`, `scheduled` and `queue` hands the sends to `ctx.waitUntil`: they reach Fita after the response, without making it slower. An error that escapes the handler goes to Fita as unhandled, with the request's method, and is thrown again, as if Fita weren't there. The path doesn't go: it can carry a token or an e-mail (`/reset/<token>`), and a worker has no route template to send instead. To send the route, catch the error and call `fita.captureError(error, fields, { method, path: '/orders/[id]' })`.

Sends made outside `withFita`'s handlers (in a Durable Object, say) go through `fita.withExecutionContext(ctx)`, which does the same for that request.

## Vercel Edge and Deno

```js
import { fita } from '@fita-sh/edge';

fita.init({ service: 'edge-api' }); // the key comes from FITA_KEY where the runtime has `process.env`

export default async function handler(request, context) {
	const app = fita.withExecutionContext(context); // Vercel's `context.waitUntil`
	app.info('request', { path: new URL(request.url).pathname });
	return new Response('ok');
}
```

Without a `waitUntil`, call `await fita.flush()` before returning.

## What it does

- **Logs:** `debug/info/warn/error(message, fields)`, in batches, gzipped where the runtime has `CompressionStream`, capped at 10,000 logs per 5 s (`burst`).
- **Errors:** `captureError(error, fields, { method, path })`, with the `cause` chain, as Sentry envelopes. The same error goes once.
- **Product analytics:** `identify(id, { email, company, properties })` and `track(event, properties)`. The properties decide the flag rules by property; only those named in `keepProperties` are sent and kept.
- **Flags:** `flag(name, fallback)` and `variant(name, fallback)` decide on the spot, with the same rules and the same result as every other Fita SDK. The rules are fetched on the first call and again after `flagsIntervalMs` (30 s), in the background, while the ones in memory keep answering; `await fita.ready()` waits for the first ones.
- **The user:** `forUser(id, traits)` gives a client whose logs, errors, events and flags are that user's, on any runtime. `withUser(id, fn)` (or `withUser(id, traits, fn)`) does the same through `AsyncLocalStorage` where the runtime has it (Vercel Edge; Workers with the `nodejs_als` flag).

## What is hidden before it leaves the app

Passwords, tokens, keys, `authorization` and cookies are replaced by `[redacted]` before anything is sent, in fields, in messages and in URLs. `true`, `false` and a count of tokens (`prompt_tokens: 812`) stay, and `redact: { allow: ['token_count'] }` lets an exact name through, in the clear (never `Bearer …` or a JWT). The values in what a database driver or an ORM's debug log writes are hidden too, except one with no quotes in a query and what your own code writes. More fields with `redact: ['badge', /^internal_/]`, and the last word with `beforeSend(item)`.

## Configuration

| Option                 | Default                                                  |                                           |
| ---------------------- | -------------------------------------------------------- | ----------------------------------------- |
| `key`                  | `FITA_KEY`                                               | the project's secret key                  |
| `service`              | `edge`                                                   | the service name                          |
| `env`                  | `production`                                             | in `development`, prints and doesn't send |
| `release`              |                                                          | the deploy's version                      |
| `host`                 | the key's region                                         | another ingest host (HTTPS)               |
| `logLevel`             | `info` in production                                     | the minimum level                         |
| `batch`                | `{ intervalMs: 1000, maxItems: 500, maxBytes: 1048576 }` |                                           |
| `burst`                | `{ max: 10000, periodMs: 5000 }`                         | `false` turns it off                      |
| `keepProperties`       | `[]`                                                     | the user's properties Fita keeps          |
| `redact`, `beforeSend` |                                                          | see above                                 |
| `flagsIntervalMs`      | `30000`                                                  |                                           |
| `enabled`              | `true`                                                   | `false` turns everything off              |

Traces and metrics aren't sent from the edge yet: the runtimes have no OpenTelemetry of their own.
