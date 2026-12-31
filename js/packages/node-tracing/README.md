# @fita-sh/node-tracing

Traces for the Node.js SDK of [Fita](https://fita.sh), an observability platform that keeps logs, errors, traces, metrics, product analytics and feature flags in one place. It works through OpenTelemetry: each incoming request (http and Express) and each outgoing call (http and `fetch`) becomes a span, and `@fita-sh/node` connects the rest. Logs and errors carry the trace, and the request's span carries the user from `withUser` and the variant of each flag that was read.

## Install

```sh
npm install @fita-sh/node@~0.3.0 @fita-sh/node-tracing@~0.3.0
```

OpenTelemetry belongs to the app: it comes as a peer dependency, which npm and pnpm install along with this package (with Yarn, install the `@opentelemetry/*` packages it asks for). This way **you update OpenTelemetry in your normal flow**, without waiting for a release of ours, and the app has a single OpenTelemetry.

## Quick start

```sh
node --import @fita-sh/node/register app.js
```

With this package installed, the `register` of `@fita-sh/node` turns tracing on before the app loads http and the database. If the app itself calls `fita.init`, use `node --import @fita-sh/node-tracing/register app.js`.

- **The fraction of requests:** `sampleRate: 0.1` (10%) in `fita.init`, or `FITA_SAMPLE_RATE=0.1`, which wins over everything. **A request with an error is always sent whole**, sampled or not: the spans of an unsampled trace stay in memory until it ends, and are sent if any of them had an error. An error is the error status, `error.type`, the `exception` event or a 5xx from the server. There are limits (1,000 spans per trace, 1,000 traces waiting, 50,000 spans held in total, 60 s of waiting): past any of them, a trace without an error is left out and the SDK warns once. Sampling is by `trace_id`, with the same cut in every language; the `sampled` flag of an incoming `traceparent` does not decide (browsers mark all of them).
- **Between your services:** an outgoing call carries the `traceparent` only to the addresses in `tracePropagationTargets`, in `fita.init` (or `FITA_TRACE_PROPAGATION_TARGETS=api.example.com,*.internal.example`), and to none by default, so the trace's id doesn't go to other companies. Name your own services, or each one starts a trace of its own. A job in a queue (BullMQ, RabbitMQ, Kafka) always continues the trace.
- **Postgres, MySQL, Redis, Prisma, Mongo, BullMQ, Express, Koa, Nest and others:** install each one's OpenTelemetry instrumentation in the app (`@opentelemetry/instrumentation-pg`, `@prisma/instrumentation`, `@appsignal/opentelemetry-instrumentation-bullmq`…), and it turns on by itself. With `startTracing({ instrumentations: [...] })`, only those in the list turn on (and Express's, if installed). They don't come with the package, so that it brings in less third-party code.
- **A library newer than its instrumentation** (mongodb 8, today) gets a warning on the console: its calls don't appear in the traces until OpenTelemetry supports it.
- **Nothing new on the network:** spans go out through the queue, the key and the redaction of `@fita-sh/node`. A `?token=` in an address becomes `[redacted]`, request headers are not recorded, and the SDK's own requests don't become spans.

## An app that already has OpenTelemetry

Don't use `register` or `startTracing`: add Fita's processor to the OpenTelemetry the app already sets up.

```js
import { NodeSDK } from '@opentelemetry/sdk-node';
import { fitaSpanProcessor } from '@fita-sh/node-tracing';

new NodeSDK({ spanProcessors: [fitaSpanProcessor()], instrumentations: [/* the app's */] }).start();
```

Spans go out through Fita with the same redaction, and flags, users, logs and errors are linked to the trace. In this case, sampling is the app's, and so is where the `traceparent` goes. If `startTracing` is called in an app that already has OpenTelemetry, it doesn't turn on a second one: it only warns on stderr.

This package has no dependencies of its own: OpenTelemetry belongs to the app. `@fita-sh/node` still has no dependencies at all, and if you don't want traces you don't install this one.
