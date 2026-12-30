# @fita-sh/node

The Node.js SDK for [Fita](https://fita.sh), an observability platform that keeps logs, errors, traces, metrics, product analytics and feature flags in one place. No dependencies, Node.js 22.18 or later.

## Install

```sh
npm install @fita-sh/node@~0.2.0
```

## Quick start

Set `FITA_KEY` to the secret key of your Fita project, and turn the SDK on when the app starts:

```js
import { fita } from '@fita-sh/node';

fita.init({ service: 'checkout' }); // the secret key comes from FITA_KEY

app.post('/v1/checkout', (req, res) =>
	fita.withUser(req.user.id, async () => {
		if (fita.flag('free-shipping', false)) applyFreeShipping(req.body);
		try {
			await charge(req.body);
			fita.info('charged', { order: req.body.order });
		} catch (err) {
			fita.captureError(err, { order: req.body.order });
			res.status(502).end();
		}
	})
);
```

The SDK never takes the app down: if Fita is unreachable, the app carries on, and flags answer with the last rules they got or with your fallback.

## What it does

- **Logs:** `fita.debug/info/warn/error(message, fields)`, or with an error in place of the fields (`fita.error('payment failed', err)`), which goes with its stack and its cause, plus what the app writes with `console.*`, pino, winston and bunyan (see below). A line the app writes alone as JSON, with a `message` or `msg` (`console.log(JSON.stringify({ message: 'order paid', severity: 'warning', order: 88231 }))`), becomes that message, with its level (`level` or `severity`) and the rest as fields you can filter on.
- **Errors:** `fita.captureError(err)`. Unhandled errors (`uncaughtException` and `unhandledRejection`) are sent automatically, and the process does what it would do without the SDK: it exits with 1 when nobody handles them, and carries on when the app has its own listener. A 500 in a framework goes through that framework's integration (see below). Each error is sent only once, wherever it comes from, with the errors that caused it and the ones inside an `AggregateError`. The code and the names that the system or the database driver put on it go as fields (`error.code: 23505`, `error.constraint`, `error.table`); what holds a row's values or a whole request (pg's `detail`, mysql2's `sql`, axios's `config`) doesn't.
- **Flags:** `fita.flag(name, fallback)` and `fita.variant(name, fallback)` answer right away, with the rules in memory. To wait for the rules at startup, `await fita.ready()`. After `fita.close()`, they keep answering with the last rules. `fita.getBrowserFlags()` gives the flags Fita marks for the browser, decided for the request's user, in the shape `@fita-sh/browser`'s `bootstrap` takes, so the page's first paint has the right variant; a flag meant only for the server never comes in it. Write it in the page with `toHtmlJson`, which escapes what could close the `<script>` (a flag's value is written in Fita, not in your code): `<script>window.FITA_FLAGS = ${toHtmlJson(fita.getBrowserFlags())}</script>`. A framework that serializes the page's data for you (SvelteKit's `load`, Next's props) already does this. `fita.getAllFlags()` gives every flag, for the server's own use: never put it in the page. An exposure goes once a day per flag, user and variant; for a rule by cohort, only once Fita has said the user's cohorts (until then, the flag answers as if the user were in none). Neither of the two calls counts one: the browser counts it when the page reads the flag.
- **Analytics:** `fita.track(event, properties)` and `fita.identify(id, { email, company, properties })`.
- **What the app knows about the user**, for the flag rules by property: `fita.withUser(id, { properties: { plan: 'pro' } }, fn)`, for the request, or `properties` in `identify`. They only decide flags. To also see one on the person's page in Fita and group people by it, name it in `init({ keepProperties: ['plan'] })`: only those are sent. The device, for the rules by device, comes from the request's `User-Agent`. With nobody signed in, `fita.withUser(req.user?.id, fn)` runs `fn` with no user.
- **Metrics:** `fita.metric(name, value, labels)`, plus the process and request metrics, which are automatic (see below).
- **Traces:** with `@fita-sh/node-tracing` installed, `node --import @fita-sh/node/register app.js` turns tracing on too: each request becomes a trace, with its logs, errors and flags.
- **The request's context:** `fita.withFields({ tenant: 'acme' }, fn)` puts fields on every log and error inside (Sentry's tags and context); nested ones add up, the inner ones win, and a log's own fields win over all. The last 50 steps of the request (its logs, with the level and the message, and its outgoing HTTP requests, with the method, the URL without the query and the status) go with its error as breadcrumbs. The URL's path goes without what can be a secret (the whole path of a Slack, Discord, Teams or Telegram webhook, and any segment that looks like a token, an e-mail or an id), so a webhook or a signed link doesn't leave with the error. They are kept per request, never for the whole process: each request the HTTP server receives, a `withUser`, a `withFields` and a wrapped function handler are a request of their own, and outside one the error goes without them. `breadcrumbs: false` turns them off.
- **Spans of your own:** `fita.span('charge', () => charge(order), { 'order.id': order.id })` times a block inside the request's trace, with `@fita-sh/node-tracing` on; without it, it only runs the function. It returns what the function returns (or its promise) and lets its error through, marking the span.
- **Queries:** a query that only runs when awaited (knex, Prisma, Mongoose) runs inside `fita.span` and `fita.withHeartbeat`, which wait for it. `fita.withUser` and `fita.withFields` give it back as it is: await it inside (`fita.withUser(id, async () => await db.query())`), so an error of it still carries the user.
- **Heartbeats:** `fita.heartbeat('backup-nightly')` says a job ran (`'error'` as the second argument, that it failed), and `await fita.withHeartbeat('backup-nightly', job)` runs it and says how it went, with the duration. It goes as the Sentry check-in, so the heartbeat with that slug in Monitors has to accept the Sentry check-in (an option in it, off by default).
- **Function handlers (AWS Lambda):** `export const handler = wrapHandler(async (event, context) => …)`, from `@fita-sh/node/lambda`. Before the handler answers, it waits up to 2 s for what the invocation sent to reach Fita (the process can be frozen right after), sends an error that escapes as unhandled (`aws-lambda`) and throws it again. Each invocation is a request of its own.
- **Serverless and scripts:** `await fita.flush()` at the end of the function, or `await fita.close()` at the end of the script. Without them, the SDK doesn't hold the process open: when it ends, it waits up to 2 s for what is left to send, even if Fita is unreachable.
- **An app that handles `SIGTERM` itself:** `process.exit` in your handler ends the process before the SDK sends what is left, such as the last minute's metrics. Call it after `await fita.close()`: `process.on('SIGTERM', () => server.close(async () => { await fita.close(); process.exit(0); }))`.

## What is hidden before it leaves the app

Passwords, tokens, keys, `authorization` and cookies become `[redacted]` before anything is sent, by field name and also in the middle of a text (`?token=…`, `Bearer …`, a JWT). This includes an object the app writes into the text: in ``fita.info(`login ${JSON.stringify(body)}`)``, in `console.log(body)` or in an error's message, the value is hidden by the field name, with the same options.

What can't be a secret stays: `hasPassword: true`, and a count of tokens (`prompt_tokens: 812`, `maxTokens: 4096`). To let another field through, name it exactly: `redact: { allow: ['token_count'] }`. Its value then goes to Fita in the clear, and the SDK warns once when the name is a credential's. `Bearer …` and a JWT are hidden even then. Fita masks fields by name on its side too: let the same field through there, in the project's Logs, under "O que guardar".

What a database driver or an ORM writes in a text loses its values too, and no option lets them through: the password of a connection address, the row a database quotes in its error, and the query an ORM logs in debug (Prisma, Drizzle, knex, Sequelize, TypeORM), which keeps its shape. Some values can't be told from the rest, and are sent: one written with no quotes in a query (`where name = ana`), one between double quotes when nothing says that the database is MySQL, the names of the fields of a MongoDB document, and what your own code writes in an error or a log.

CPF and CNPJ (the Brazilian taxpayer ids) and card numbers also become `[redacted]` by default, by field name and by format; `patterns: false` turns off the search by format. An email the app writes in a log is sent, and the Fita dashboard masks it; to keep it from being sent, `redact: ['email']` hides the field, and `beforeSend` changes the text.

The full documentation is at https://fita.sh/docs/sdk.

## Metrics

```js
fita.metric('queue.emails', queue.length); // the last value of the minute
fita.metric('orders', 1, { gateway: 'pix' }, { type: 'counter' }); // the sum of the calls
fita.metric('charge.duration', 0.84, {}, { type: 'histogram', unit: 's' }); // for the p95
```

The SDK adds up in the process and sends one point per combination of labels every minute: calling it on every request is cheap. What changes on each one (the order id, the email) can't be a label: past 500 combinations per metric, new ones add up in a single series, and the SDK warns on the console.

Automatic, with OpenTelemetry's names:

- **requests:** `http.server.request.duration`, in seconds, by method, route and status, with no need for tracing. The route is the template (`/orders/:id`), and the address is never sent. Express gives it by itself, with the template of where the router is mounted (with `router` before 2.3, in Express 5, only the route's template), and so does Next (`next start`), from the route it keeps on the request; Fastify, Koa (with `@koa/router`), Hono, SvelteKit and Nuxt, through the integration below (in Hono 5, `fitaHono(fita, { routePath })`, with the `routePath` from `hono/route`). With tracing on, the request's span gets the same route. Node's HTTP/2 is not measured;
- **the process:** `process.cpu.utilization`, `process.memory.usage`, `v8js.memory.heap.used`, `v8js.gc.duration`, `nodejs.eventloop.utilization` and `nodejs.eventloop.delay.p99`. In a function (Lambda, Vercel), they are not sent.

Metrics count towards the plan's GB, at 30 bytes per point (a distribution, one point per bucket): the process metrics take about 50 MB a month per process, and each route in use, up to 20 MB. `metrics: 'app'` (or `FITA_METRICS=app`) keeps only those from `fita.metric`, and `off` turns them all off.

## Loggers and frameworks

Each integration is a path of the package, which only loads when the app imports it and doesn't bring the library: that belongs to the app. Logs keep going where they went, and Fita is one more destination. From the framework, only the request's route is sent, for the metrics, and errors with status 500 or above, with the user and the flags of the `withUser` they came from; the app's response, middleware order and error handler stay as they were. An error carries the route's template (`/orders/:id`, `/orders/[id]`), never the filled-in address, where a segment can carry a token or an email; when the route can't be known (Koa without `@koa/router`, Hono 5 without `routePath`), it goes with the method only.

| Library   | How                                                                                                           |
| --------- | ------------------------------------------------------------------------------------------------------------- |
| pino      | `pino({}, pino.multistream([{ stream: process.stdout }, { stream: fitaPino() }]))`, from `@fita-sh/node/pino` |
| winston   | `transports: [new winston.transports.Console(), fitaWinston()]`, from `@fita-sh/node/winston`                 |
| bunyan    | `streams: [{ stream: process.stdout }, { type: 'raw', stream: fitaBunyan() }]`, from `@fita-sh/node/bunyan`   |
| Express   | `app.use(fitaErrorHandler())` after the routes, from `@fita-sh/node/express`                                  |
| Fastify   | `await app.register(fitaFastify())`, from `@fita-sh/node/fastify`                                             |
| Koa       | `app.use(fitaKoa())` as the first middleware, from `@fita-sh/node/koa`                                        |
| Hono      | `app.use(fitaHono())` before the routes, from `@fita-sh/node/hono`                                            |
| Nest      | `{ provide: APP_FILTER, useClass: FitaExceptionFilter }`, from `@fita-sh/node/nest`                           |
| Next      | `onRequestError` in `instrumentation.ts`, from `@fita-sh/node/next` (only on the `nodejs` runtime; below)     |
| SvelteKit | `fitaHandle()` in `handle` and `fitaHandleError()` as `handleError`, from `@fita-sh/node/sveltekit` (below)   |
| Nuxt      | `fitaNitro()` in a Nitro plugin and `fitaNuxtPage()` in a server plugin, from `@fita-sh/node/nuxt` (below)    |

**SvelteKit** (2 and 3), in `src/hooks.server.ts`, where the server starts:

```ts
import { sequence } from '@sveltejs/kit/hooks';
import { fita } from '@fita-sh/node';
import { fitaHandle, fitaHandleError } from '@fita-sh/node/sveltekit';

fita.init({ service: 'web' });

export const handle = sequence(
	fitaHandle(fita, { user: (event) => event.locals.user?.id }),
	yourHandle // the one that reads the session and sets `event.locals.user`
);
export const handleError = fitaHandleError(fita, yourHandleError); // yours is optional
```

`fitaHandle` goes first, as `sentryHandle` does, and names the request by its route id (`/orders/[id]`) in the request duration (with adapter-node, through `event.platform.req`). With `user`, the request runs as that user: the logs, errors, events and flags inside carry them. The function is read when the request first needs the user (a log, an error, an event, a flag) and once more at its end, so it sees what your own `handle` puts in `locals` after it. It may also return a promise, which is awaited before the request goes on: then read the session from the request itself (`event.cookies`), because your `handle` hasn't run yet. `fitaHandleError` sends, once, the error SvelteKit didn't expect: in SvelteKit 3, the `unknown` kind (an `error()` of the app, a 404 or a validation failure are answers); in SvelteKit 2, a status of 500 or above. Then it calls yours and returns what it returns; without yours, it prints the error's stack, as SvelteKit's own hook does. Both take SvelteKit's types: `Handle`, and your `HandleServerError` with your `App.Locals` and `App.Error`.

For traces, turn on SvelteKit's own spans (`tracing: { server: true }` in the `sveltekit()` plugin of `vite.config`), install `@opentelemetry/api` in the app itself (`npm install @opentelemetry/api`: SvelteKit imports it from the app, and with pnpm the copy `@fita-sh/node-tracing` brings isn't visible there, so the server stops with `tracing_api_missing`), and run with `node --import @fita-sh/node-tracing/register build/index.js`. The browser's half is `@fita-sh/browser/sveltekit`.

**Nuxt** (4, on Nitro 2), in `server/plugins/fita.ts` and `plugins/fita.server.ts`:

```ts
// server/plugins/fita.ts
import { fita } from '@fita-sh/node';
import { fitaNitro } from '@fita-sh/node/nuxt';

fita.init({ service: 'web' });

// getUserSession is nuxt-auth-utils'; with your own session, read it from the request the same way
export default defineNitroPlugin((nitroApp) =>
	fitaNitro(fita, nitroApp, { user: async (event) => (await getUserSession(event)).user?.id })
);
```

```ts
// plugins/fita.server.ts: the page's route, which Nitro only knows as its catch-all
import { fitaNuxtPage } from '@fita-sh/node/nuxt';

export default defineNuxtPlugin((nuxtApp) => {
	fitaNuxtPage(nuxtApp);
});
```

`fitaNitro` sends, once, the error Nitro caught, unless it is an answer the app chose (a 3xx or 4xx thrown with `createError`), with the method and the route (`/orders/:id`); an error h3 wrapped goes as your code threw it. It names the request by the route in the request duration: the server routes by the one Nitro matched, and the pages by the page's, with `fitaNuxtPage`. With `user`, the request runs as that user, as in SvelteKit: a promise is awaited before your server middleware runs, so read the session from the request itself (the cookie, `getUserSession`); a value that isn't there yet is read again when the request needs the user, so `(event) => event.context.user?.id` sees what your middleware puts there. Nitro keeps the process up when an error escapes, as it does without Fita; the SDK still sends it. For traces, run the built server with `node --import @fita-sh/node-tracing/register .output/server/index.mjs`. The browser's half is `@fita-sh/browser/nuxt`.

**Next** (App Router; checked on Next 16), in `instrumentation.ts`, at the project's root (or in `src/`):

```ts
import type { Instrumentation } from 'next';

export async function register() {
	if (process.env.NEXT_RUNTIME === 'nodejs') (await import('@fita-sh/node')).fita.init();
}

export const onRequestError: Instrumentation.onRequestError = async (...args) => {
	if (process.env.NEXT_RUNTIME === 'nodejs')
		(await import('@fita-sh/node/next')).onRequestError(...args);
};
```

The error goes with the route's path (`/orders/[id]`), never the address. The request duration takes the route Next matched, from what `next start` keeps on the request (its internal state, read only: if a Next version stops keeping it, the route just doesn't go). Next has no hook around every request: run each route as its user with `fita.withUser`. Next bundles the server's code, and the SDK keeps one client per process however many copies it gets. For traces, start Next with the tracing loaded first: `NODE_OPTIONS='--import @fita-sh/node-tracing/register' next start`; Next's own spans (the route, the render) come in the same trace. On the Edge runtime, use `@fita-sh/edge`. The browser's half is `@fita-sh/browser/next`.

Nest is the only one the SDK imports (Fita's filter extends Nest's), as an optional peer dependency: if you don't use Nest, nothing extra is installed.

## Stacks in your original code

When a bundler builds the site or the server, the error's stack arrives with the names and lines of the minified file. Send the source map in the build, with Sentry's plugins for Vite and webpack (or with `sentry-cli sourcemaps inject` and `upload`), using Fita's address and the **secret** key, which stays only in CI:

```js
// vite.config.js
import { sentryVitePlugin } from '@sentry/vite-plugin';

export default {
	build: { ssr: 'src/server.js', sourcemap: 'hidden' },
	plugins: [
		sentryVitePlugin({
			url: 'https://in-br.fita.sh',
			authToken: process.env.FITA_KEY,
			org: 'my-company', // not used by Fita: the project is the key's
			project: 'my-shop',
			telemetry: false,
			sourcemaps: { filesToDeleteAfterUpload: ['dist/**/*.map'] }
		})
	]
};
```

The plugin puts an id in each file, and the SDK sends the ids of the files in the stack along with the error: no `release` needed. Without a plugin, nothing changes in what is sent.

## Configuration

Everything can also be set by environment variable (`FITA_KEY`, `FITA_SERVICE`, `FITA_ENV`, `FITA_RELEASE`, `FITA_LOG_LEVEL`, `FITA_SAMPLE_RATE`, `FITA_TRACE_PROPAGATION_TARGETS`, `FITA_METRICS`, `FITA_IGNORE_PATHS`, `FITA_TRACE_ROUTINE`, `FITA_IGNORE_STATIC_ASSETS`, `FITA_REGION`, `FITA_HOST`), which wins over the code. `FITA_ENABLED=false` turns everything off, as `enabled: false` does.

- `release`: the deploy's version, so Fita can tell which deploy an error started in. Without it, `FITA_RELEASE` or the commit the deploy platform reports (Vercel, Render, Railway, Heroku, GitHub Actions, GitLab CI); with none, the SDK warns once on the console and sends no version. See [The release in Kubernetes](#the-release-in-kubernetes).
- `service`: without it, `OTEL_SERVICE_NAME`, the `name` in the app's `package.json`, or `node`.
- `env`: `production` by default. In `development`, it writes to the console what it would send, and sends nothing.
- `logLevel`: `info` in production, `debug` elsewhere.
- `sampleRate`: the fraction of requests that become traces (with `@fita-sh/node-tracing`); a request with an error is always sent whole.
- `tracePropagationTargets`: which addresses get the `traceparent` in outgoing calls (with `@fita-sh/node-tracing`), so your other services continue the trace: `['api.example.com', '*.internal.example', 'https://example.com/v2', /regex/]`, or `['*']` for all. **None by default**: the trace's id doesn't go to other companies.
- `flagsIntervalMs`: how often to fetch the flag rules: `30000` by default, from 1 s to 1 h.
- `metrics`: `all` (the default), `app` (only those from `fita.metric`) or `off`.
- `ignorePaths`: more paths whose requests become neither a trace nor a point of the request duration. The health probes and the metrics scrape (`/health`, `/healthz`, `/ready`, `/readyz`, `/livez`, `/metrics`) are always left out, with the paths under them; `ignorePaths: ['/saude']` adds yours, and so does `FITA_IGNORE_PATHS=/saude,/ping`.
- `burst`: at most 10,000 logs per 5 s by default (Logtail's), so a loop that logs without stopping doesn't spend the plan's GB. Warnings and errors count apart, so a flood of info can't bury them. The ones over it are dropped, the console warns once per window, and a warn log (`fita.dropped`) says how many. `{ max, periodMs }` changes it; `false` turns it off.
- `traceRoutine`: `true` (or `FITA_TRACE_ROUTINE=true`) keeps the probes and the scrape as traces and request metrics.
- `ignoreStaticAssets`: on by default, as in Sentry. A GET to a static file (a script, a style, a font, an image, `favicon.ico`, `robots.txt`) or to a framework's build (`/_app/immutable/`, `/_app/version.json`, `/_next/static/`, `/_nuxt/`) becomes neither a trace nor a point of the request duration; `false` (or `FITA_IGNORE_STATIC_ASSETS=false`) keeps them.
- `ignoreErrors`: errors never sent, as in Sentry: a text matches when it appears in the message or in `Type: message`, and a regular expression when it finds itself in either (`['ECONNRESET', /^AbortError:/]`).
- `breadcrumbs`: `false` stops sending the request's last steps with its error; `{ fullPaths: true }` keeps the whole path of each URL in them and in the span of an outgoing request, with what can be a secret in it.
- `keepProperties`: the names of the user's properties that `identify` sends for Fita to keep; none by default.
- `region`: `br`, `us` or `de`. The key already says its own, and the key's is the one used.
- `batch`: `{ intervalMs: 1000, maxItems: 500, maxBytes: 1048576 }`, whichever comes first. The maximums can only be lowered; the interval goes from 100 ms to 60 s.

## The release in Kubernetes

Kubernetes reports no commit, so the SDK has nothing to discover. Two ways to give it one:

- **In the image, at build time:** `ARG GIT_SHA` and `ENV FITA_RELEASE=$GIT_SHA` in the Dockerfile, with `docker build --build-arg GIT_SHA=$(git rev-parse --short HEAD)`.
- **In the pod, from a label:** put the commit in a label of the pod template when deploying, and read it with the downward API:

```yaml
spec:
  template:
    metadata:
      labels:
        app.kubernetes.io/version: '9f3c2ab' # the commit, set by the deploy (kustomize, helm, sed)
    spec:
      containers:
        - name: web
          env:
            - name: FITA_RELEASE
              valueFrom:
                fieldRef:
                  fieldPath: metadata.labels['app.kubernetes.io/version']
```
