# @fita-sh/node against @sentry/node, @logtail/node and posthog-node

What the three SDKs a Node app would otherwise install do that `@fita-sh/node` doesn't, written in December 2026 against
@sentry/node 10, @logtail/node 0.5 and posthog-node 5. The Node SDK comes first: once a gap is closed here, with its
contract cases, the other languages copy it (`docs/new-language.md`).

Each gap has a recommendation: **now** (small, clearly needed, done in this round), **next** (worth doing before the
other languages copy the Node SDK), **later** (wait for someone to ask) or **no** (doesn't fit Fita).

## What is already on par

| Area                                                                                                                           | Fita                         | Compared with                                                 |
| ------------------------------------------------------------------------------------------------------------------------------ | ---------------------------- | ------------------------------------------------------------- |
| Logs with fields, levels, batching, gzip, retries with `Retry-After`, the queue capped by size                                 | yes                          | @logtail/node                                                 |
| Burst cap (10,000 logs per 5 s, a summary of what was dropped)                                                                 | yes, `contract/burst.json`   | @logtail/node `burstProtection*`                              |
| Console capture and the pino, winston and bunyan bridges                                                                       | yes                          | @logtail/winston, @logtail/pino                               |
| Errors as Sentry envelopes, the `cause` chain, debug ids for source maps, the same error sent once                             | yes                          | @sentry/node                                                  |
| Uncaught exceptions and unhandled rejections, flush before the process exits                                                   | yes                          | @sentry/node `onUncaughtException`, `onUnhandledRejection`    |
| Request metrics with the route template, runtime metrics, the event loop                                                       | yes                          | @sentry/node (spans), Better Stack collector                  |
| Tracing through OpenTelemetry with the installed instrumentations                                                              | yes, `@fita-sh/node-tracing` | @sentry/node (OpenTelemetry inside)                           |
| Express, Fastify, Koa, Hono, Nest, Next, SvelteKit and Nuxt on the server                                                      | yes                          | @sentry/node, @sentry/nextjs, @sentry/sveltekit, @sentry/nuxt |
| SvelteKit, Nuxt and Next in the browser (the errors the framework catches)                                                     | yes, `@fita-sh/browser`      | @sentry/sveltekit, @sentry/nuxt, @sentry/nextjs               |
| Edge runtimes (Workers, Vercel Edge, Deno)                                                                                     | yes, `@fita-sh/edge`         | @sentry/cloudflare, @logtail/edge                             |
| `identify`, `track`, flags evaluated locally from the rules, cohorts asked to the API, one exposure per user and variant a day | yes                          | posthog-node with `personalApiKey`                            |
| Redaction that the app can't turn off for secrets, and `beforeSend`                                                            | yes                          | Sentry `beforeSend` + `sendDefaultPii`, Logtail middleware    |
| The proxy from the environment (`NODE_USE_ENV_PROXY` / `--use-env-proxy`)                                                      | yes                          | Sentry `proxy`                                                |

## Gaps

### Errors (against @sentry/node)

| Gap                                                                         | What it is there                                                          | Recommendation                                                                                                                                                              |
| --------------------------------------------------------------------------- | ------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Breadcrumbs                                                                 | The last logs, requests and queries before the error, inside the event    | **done (0.3)**: the last 50 logs and outgoing HTTP requests of the request, kept per request, with the secrets of a URL's path hidden (`contract/breadcrumbs.json`).        |
| Tags and context per request (`setTag`, `setContext`, `setExtra`)           | Fields that go with every log and error of the request                    | **done (0.3)**: `fita.withFields(fields, fn)`.                                                                                                                              |
| `ignoreErrors`                                                              | A list of messages or types never sent                                    | **done (0.3), in every language (`contract/ignore_errors.json`).**                                                                                         |
| `AggregateError` and the driver's fields (`linkedErrors`, `extraErrorData`) | The errors inside go with it; any property of the error goes in a context | **done (0.3)**: the errors inside, and `error.code`, `error.constraint` and other names from a closed list: everything on the error would send a row's values and requests. |
| `tracePropagationTargets`                                                   | Which addresses get the trace headers; all by default                     | **done (0.3)**, with none by default: the trace's id stays out of other companies.                                                                                          |
| Context lines                                                               | The source lines around each frame, read from disk                        | **later.** Useful for apps that don't bundle; Fita shows frames from source maps already.                                                                                   |
| Local variables of each frame                                               | Through the inspector                                                     | **later.** Costly (the inspector stops the process) and a redaction risk.                                                                                                   |
| ANR (event loop blocked for seconds)                                        | A thread watches the main one and sends an event with its stack           | **later.** The runtime metrics already show the event loop's delay; an alert on that metric answers most of it.                                                             |
| Release health (sessions)                                                   | Crash-free sessions per release                                           | **no.** Fita has no product for it; error counts per release cover the need.                                                                                                |
| Profiling                                                                   | `@sentry/profiling-node`                                                  | **no** for now: no product in Fita reads profiles.                                                                                                                          |
| Cron check-ins (`withMonitor`)                                              | The job reports start and end; the product alerts when it doesn't run     | **done (0.3)**: `fita.heartbeat(slug)` and `withHeartbeat(slug, fn)`, through the Sentry check-in with the project key; the heartbeat must accept the Sentry check-in.      |
| Custom spans without importing `@opentelemetry/api` (`startSpan`)           | One call to time a block                                                  | **done (0.3)**: `fita.span(name, fn, attributes)`.                                                                                                                          |
| AWS Lambda / serverless wrapper                                             | Flushes at the end of each invocation, before the freeze                  | **done (0.3)**: `wrapHandler(fn)` from `@fita-sh/node/lambda`.                                                                                                              |

### Logs (against @logtail/node)

| Gap                                                                  | What it is there           | Recommendation                                                                                           |
| -------------------------------------------------------------------- | -------------------------- | -------------------------------------------------------------------------------------------------------- |
| The caller's file, line and function in each log (`context.runtime`) | On by default there        | **later**, as an option. It costs a stack trace per log; with tracing on, the span already says where.   |
| Middleware (`logtail.use(fn)`) that changes every log                | Enrichment and filtering   | **no**: `beforeSend` is the same thing, for every kind of item.                                          |
| `sendLogsToConsoleOutput`                                            | Also writes to the console | **no**: the app's console still writes (Fita only listens), and `development` prints what would be sent. |

### Product analytics and flags (against posthog-node)

| Gap                                              | What it is there                                                                                              | Recommendation                                                                                                                                                                                                                                                                                                                                                                                         |
| ------------------------------------------------ | ------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `getAllFlags(user)` to bootstrap the browser     | The server decides every flag once and hands the result to the page, so the first paint has the right variant | **done (0.3)**: `fita.getBrowserFlags()` (only the flags marked for the browser), `toHtmlJson` to write them in the page, and `bootstrap` in `@fita-sh/browser`; `getBrowserFlags` needs Fita to send `client_side` in the rules. `fita.getAllFlags()` is the server's. Unlike PostHog's single `getAllFlags`, the page has a call of its own, so a server-only flag can't reach the HTML by accident. |
| Person properties for flags (`personProperties`) | Properties the app gives at evaluation, for rules by property                                                 | **done (0.3)**: `withUser(id, { properties }, fn)` and `identify`, with `contract/person.json`; `keepProperties` names the ones Fita stores.                                                                                                                                                                                                                                                           |
| Groups (`groupIdentify`, flags by company)       | Analytics and rollouts per account                                                                            | **next** with product: the `company` trait already goes in `identify` and flags can target it; group analytics is a product decision first.                                                                                                                                                                                                                                                            |
| `alias`                                          | Joins two ids of the same person                                                                              | **later.** The browser joins the visitor to the person on `identify`; on the server the id is already the person's.                                                                                                                                                                                                                                                                                    |
| Flag payloads per variant                        | JSON per variant                                                                                              | covered: `config` flags return their value in `variant`.                                                                                                                                                                                                                                                                                                                                               |
| `$set_once`                                      | Traits that don't overwrite                                                                                   | **later.**                                                                                                                                                                                                                                                                                                                                                                                             |
| `disableGeoip`                                   | Geolocation from the server's IP                                                                              | **no**: server events don't get geolocated in Fita.                                                                                                                                                                                                                                                                                                                                                    |

## The frameworks

Checked against @sentry/sveltekit, @sentry/nuxt and @sentry/nextjs, each with a real app built and served as in
production (`e2e/sveltekit.sh`, `e2e/nuxt.sh`, `e2e/next.sh`), the browser in a real Chromium.

| Framework | Server                                                                                                                                                                                                                                                                   | Browser                                                                                                                                                                                         |
| --------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| SvelteKit | **done**: `fitaHandle` (the route id, the user) and `fitaHandleError` (only the unexpected error, with the route id).                                                                                                                                                    | **done**: `fitaHandleError` from `@fita-sh/browser/sveltekit`, the client hook, with the same rule.                                                                                             |
| Nuxt      | **done**: `fitaNitro` (Nitro's `error` hook, the matched route, the user by wrapping h3's handler, as Sentry does) and `fitaNuxtPage` (the page's route, which Nitro only knows as `/**`). Nitro 2 only; Nuxt 5's Nitro 3 is not covered yet.                            | **done**: `fitaNuxt`, through `vue:error` and `app:error`, as Sentry does; the route from the page's file.                                                                                      |
| Next      | **done**: `onRequestError`; the request duration takes the route Next keeps on the request (its internal state, read only); tracing works under Next's bundling, with Next's own spans in the trace. No hook around every request: the user is `withUser` in each route. | **done**: `captureBoundaryError` in `error.tsx` and `global-error.tsx`; the copy of a server error (with a `digest`) stays out. Next doesn't tell the browser the route: the boundary gives it. |

What stays open: Nuxt on Nitro 3 (Nuxt 5, in alpha), where the h3 app is `nitroApp.h3`; a Vue app without Nuxt, and React without Next, which have no helper yet; and the Pages Router of Next (`_error.js`), which no helper covers.

### Checked in real apps

Three shops (SvelteKit 3.5, Next 16.5 App Router, Nuxt 4.7), set up only from the READMEs, installed from the packed
packages, built and run in production mode against a real Fita, found what the scenarios, written by the SDK's own
authors, didn't. Closed in 0.3:

| Found                                                                                                                                                                      | Now                                                                                                                                                                                                                   |
| -------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| SvelteKit: `fitaHandle` first in `sequence`, as the README said, read `locals.user` before the app's own `handle` set it: no user on anything                              | the `user` function is read when the request first needs it and once more at its end, as Sentry's `setUser` in a later hook still reaches the request; a promise is awaited first (Nuxt took one already)             |
| The hooks didn't fit SvelteKit 3's types once the app typed them (`Handle` with its `App.Locals`, its `HandleServerError` and `HandleClientError`), nor Nitro's `NitroApp` | the hooks take the frameworks' types (the app's `handleError` keeps its own, as `handleErrorWithSentry` does), checked by type tests against copies of the frameworks' declarations (`js/packages/*/test/*.types.ts`) |
| The README's `instrumentation.ts` failed `next build`'s type check                                                                                                         | `onRequestError: Instrumentation.onRequestError`, in the README and in a type test                                                                                                                                    |
| SvelteKit's tracing under pnpm stopped the server (`tracing_api_missing`): SvelteKit imports `@opentelemetry/api` from the app                                             | the README says to install it in the app                                                                                                                                                                              |
| Up to 65 of 107 traces, and as many points of the request duration, were the site's scripts and styles, named only `GET`                                                   | `ignoreStaticAssets`, on by default, as @sentry/node's, plus the frameworks' build folders, in the traces and in the request duration (`contract/static-assets.json`)                                                 |
| Nuxt: Nitro's runtime chunk (`.output/server/chunks/nitro/`) counted as the app's code, and ofetch's retry made one throw two issues                                       | that chunk is the framework's, as `node_modules` is                                                                                                                                                                   |
| Nuxt in the browser: a computed that throws while rendering throws again as Vue renders the error page, two error objects broken at the same line: two issues              | the second goes no more, when it breaks at the same line within a second of the first (Sentry's Dedupe compares the whole stack, and Vue's lines differ between the two)                                              |
| An event the server tracks got `/` as its page                                                                                                                             | it goes with the request's route (`/orders/[id]`), never the address; outside a request, with none                                                                                                                    |

Left open: a browser error carries no trace id, even with the browser's traces on. Sentry puts the active span's trace
on the error; here a trace is one request (the click and the call it made), and there is no trace around a render to
put on it. Linking the error to the action it came from needs a trace per action, a change to how the browser builds
its traces. Next's prefetch requests (`Next-Router-Prefetch: 1`) count as requests of their route: @sentry/node keeps
them too, only marking the span; they are real work of the server, so they stay.

## Done in this round

- Burst cap in `@fita-sh/node` and `@fita-sh/edge`, with `contract/burst.json`.
- `@fita-sh/node/sveltekit` (`fitaHandle`, `fitaHandleError`).
- `@fita-sh/edge`.
- `@fita-sh/node-tracing/register` wraps only the modules the instrumentations patch, as @sentry/node does with
  `onlyIncludeInstrumentedModules`. Wrapping every module froze exports the module reassigns after loading, and a
  SvelteKit app answered 500 to every request.
- `fita.withFields` and per-request breadcrumbs (`contract/breadcrumbs.json`); each request the HTTP server receives
  opens its own context through the diagnostics channel, so no step goes on another user's error.
- `ignoreErrors` (`contract/ignore_errors.json`), `fita.span`, `wrapHandler` (`@fita-sh/node/lambda`), heartbeats
  through the Sentry check-in, and `getBrowserFlags` with the browser's `bootstrap`.
- Errors from Express, Fastify, Koa, Hono, Nest and Next carry the route's template, never the filled-in address;
  without a known route, only the method goes.
- The frameworks in the browser (SvelteKit, Nuxt, Next) and Nuxt on the server, above; Next's route in the request
  duration, and the framework's route on the request's span.

Server gaps found in this round, closed on Fita's side and live from its next deploy: `GET /v1/flags/rules` now says
which flags are for the browser (`client_side`), so `getBrowserFlags()` gives none against an older Fita;
and the heartbeat's option to accept the check-in by the project key now names the Fita SDK as well as Sentry Crons. It
stays off by default on purpose: a leaked key alone can't silence a heartbeat.

## Order suggested for the next round

The round above is in every language since 0.2 (Ruby, Python, PHP, Go, .NET, Java, Elixir, Swift, Flutter, Android) and
in the browser and React Native.

1. Context lines and the caller's file and line, as options.
