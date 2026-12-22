# @fita-sh/node against @sentry/node, @logtail/node and posthog-node

What the three SDKs a Node app would otherwise install do that `@fita-sh/node` doesn't, written in December 2026 against
@sentry/node 10, @logtail/node 0.5 and posthog-node 5. The Node SDK comes first: once a gap is closed here, with its
contract cases, the other languages copy it (`docs/new-language.md`).

Each gap has a recommendation: **now** (small, clearly needed, done in this round), **next** (worth doing before the
other languages copy the Node SDK), **later** (wait for someone to ask) or **no** (doesn't fit Fita).

## What is already on par

| Area                                                                                                               | Fita                         | Compared with                                              |
| ------------------------------------------------------------------------------------------------------------------ | ---------------------------- | ---------------------------------------------------------- |
| Logs with fields, levels, batching, gzip, retries with `Retry-After`, the queue capped by size                     | yes                          | @logtail/node                                              |
| Burst cap (10,000 logs per 5 s, a summary of what was dropped)                                                     | yes, `contract/burst.json`   | @logtail/node `burstProtection*`                           |
| Console capture and the pino, winston and bunyan bridges                                                           | yes                          | @logtail/winston, @logtail/pino                            |
| Errors as Sentry envelopes, the `cause` chain, debug ids for source maps, the same error sent once                 | yes                          | @sentry/node                                               |
| Uncaught exceptions and unhandled rejections, flush before the process exits                                       | yes                          | @sentry/node `onUncaughtException`, `onUnhandledRejection` |
| Request metrics with the route template, runtime metrics, the event loop                                           | yes                          | @sentry/node (spans), Better Stack collector               |
| Tracing through OpenTelemetry with the installed instrumentations                                                  | yes, `@fita-sh/node-tracing` | @sentry/node (OpenTelemetry inside)                        |
| Express, Fastify, Koa, Hono, Nest, Next and SvelteKit                                                              | yes                          | @sentry/node, @sentry/nextjs, @sentry/sveltekit            |
| Edge runtimes (Workers, Vercel Edge, Deno)                                                                         | yes, `@fita-sh/edge`         | @sentry/cloudflare, @logtail/edge                          |
| `identify`, `track`, flags evaluated locally from the rules, cohorts asked to the API, one exposure per user a day | yes                          | posthog-node with `personalApiKey`                         |
| Redaction that the app can't turn off for secrets, and `beforeSend`                                                | yes                          | Sentry `beforeSend` + `sendDefaultPii`, Logtail middleware |
| The proxy from the environment (`NODE_USE_ENV_PROXY` / `--use-env-proxy`)                                          | yes                          | Sentry `proxy`                                             |

## Gaps

### Errors (against @sentry/node)

| Gap                                                               | What it is there                                                       | Recommendation                                                                                                                                                                                                                                                                                                                      |
| ----------------------------------------------------------------- | ---------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Breadcrumbs                                                       | The last logs, requests and queries before the error, inside the event | **next.** With tracing on, Fita already links the error to its trace and its logs; without it, the error arrives alone. Keep the last 100 logs of the request's scope (`AsyncLocalStorage`, already there for `withUser`) and send them as `breadcrumbs`. Needs a contract case for the size cap and the redaction of what goes in. |
| Tags and context per request (`setTag`, `setContext`, `setExtra`) | Fields that go with every log and error of the request                 | **next.** `withUser` already carries the user; a `withFields(fields, fn)` on the same scope covers tags and context without a second concept.                                                                                                                                                                                       |
| `ignoreErrors`                                                    | A list of messages or types never sent                                 | **next.** `beforeSend` already does it, but it's Sentry's most used option and the first thing a team migrating asks for. Small, but it needs the same option in every language, so it goes with the round that copies Node.                                                                                                        |
| Context lines                                                     | The source lines around each frame, read from disk                     | **later.** Useful for apps that don't bundle; Fita shows frames from source maps already.                                                                                                                                                                                                                                           |
| Local variables of each frame                                     | Through the inspector                                                  | **later.** Costly (the inspector stops the process) and a redaction risk.                                                                                                                                                                                                                                                           |
| ANR (event loop blocked for seconds)                              | A thread watches the main one and sends an event with its stack        | **later.** The runtime metrics already show the event loop's delay; an alert on that metric answers most of it.                                                                                                                                                                                                                     |
| Release health (sessions)                                         | Crash-free sessions per release                                        | **no.** Fita has no product for it; error counts per release cover the need.                                                                                                                                                                                                                                                        |
| Profiling                                                         | `@sentry/profiling-node`                                               | **no** for now: no product in Fita reads profiles.                                                                                                                                                                                                                                                                                  |
| Cron check-ins (`withMonitor`)                                    | The job reports start and end; the product alerts when it doesn't run  | **next.** Fita has heartbeats (Monitors). A `fita.heartbeat(slug)` / `withHeartbeat(slug, fn)` that calls the heartbeat's URL fits the product exactly; it needs the heartbeat's ingest route to accept the project key.                                                                                                            |
| Custom spans without importing `@opentelemetry/api` (`startSpan`) | One call to time a block                                               | **next.** `fita.span(name, fn)` over the global tracer, a no-op without tracing.                                                                                                                                                                                                                                                    |
| AWS Lambda / serverless wrapper                                   | Flushes at the end of each invocation, before the freeze               | **next.** `withExecutionContext` in `@fita-sh/edge` already has the shape; `fita.wrapHandler(fn)` awaiting `flush` covers Lambda and Google Cloud Functions.                                                                                                                                                                        |

### Logs (against @logtail/node)

| Gap                                                                  | What it is there           | Recommendation                                                                                           |
| -------------------------------------------------------------------- | -------------------------- | -------------------------------------------------------------------------------------------------------- |
| The caller's file, line and function in each log (`context.runtime`) | On by default there        | **later**, as an option. It costs a stack trace per log; with tracing on, the span already says where.   |
| Middleware (`logtail.use(fn)`) that changes every log                | Enrichment and filtering   | **no**: `beforeSend` is the same thing, for every kind of item.                                          |
| `sendLogsToConsoleOutput`                                            | Also writes to the console | **no**: the app's console still writes (Fita only listens), and `development` prints what would be sent. |

### Product analytics and flags (against posthog-node)

| Gap                                          | What it is there                                                                                              | Recommendation                                                                                                                                                       |
| -------------------------------------------- | ------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `getAllFlags(user)` to bootstrap the browser | The server decides every flag once and hands the result to the page, so the first paint has the right variant | **next.** The rules are already in memory; it's a loop over them. The browser SDK needs a `bootstrap` option to read it.                                             |
| Groups (`groupIdentify`, flags by company)   | Analytics and rollouts per account                                                                            | **next** with product: the `company` trait already goes in `identify` and flags can target it; group analytics is a product decision first. |
| `alias`                                      | Joins two ids of the same person                                                                              | **later.** The browser joins the visitor to the person on `identify`; on the server the id is already the person's.                                                  |
| Flag payloads per variant                    | JSON per variant                                                                                              | covered: `config` flags return their value in `variant`.                                                                                                             |
| `$set_once`                                  | Traits that don't overwrite                                                                                   | **later.**                                                                                                                                                           |
| `disableGeoip`                               | Geolocation from the server's IP                                                                              | **no**: server events don't get geolocated in Fita.                                                                                                                  |

## Done in this round

- Burst cap in `@fita-sh/node` and `@fita-sh/edge`, with `contract/burst.json`.
- `@fita-sh/node/sveltekit` (`fitaHandle`, `fitaHandleError`).
- `@fita-sh/edge`.
- `@fita-sh/node-tracing/register` wraps only the modules the instrumentations patch, as @sentry/node does with
  `onlyIncludeInstrumentedModules`. Wrapping every module froze exports the module reassigns after loading, and a
  SvelteKit app answered 500 to every request.

## Order suggested for the next round

1. `withFields` and breadcrumbs (they share the scope).
2. `ignoreErrors`.
3. `fita.span` and `wrapHandler`.
4. `getAllFlags` with the browser's `bootstrap`.
5. Heartbeats from the SDK, once the route accepts the project key.
