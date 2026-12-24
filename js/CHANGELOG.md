# Changelog

All notable changes to `@fita-sh/node`, `@fita-sh/node-tracing`, `@fita-sh/browser`, `@fita-sh/browser-replay` and `@fita-sh/edge`, which go out together with the same version (`@fita-sh/react-native` keeps [its own](packages/react-native/CHANGELOG.md)). The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the versions follow the promise in [docs/versioning.md](../docs/versioning.md): a patch never changes what an app relies on; while in 0.x, a minor version may, and says so under **Breaking**.

## [Unreleased]

### Breaking

- Framework errors carry the route's template, not the request's path (`/orders/:id`, not `/orders/7`): Express (with where the router is mounted), Nest, Fastify, Koa with `@koa/router`, Hono, Next, and SvelteKit's route id. A path segment can hold a token or an email. Where the route can't be known, the error goes with the method only; add the address as a field if you need it.
- Logs are capped in bursts, by default at Logtail's 10,000 per 5 s, counting warnings and errors apart from the rest. What goes over is dropped, and one `fita.dropped` warn log says how many. `burst: { max, periodMs }` changes it and `burst: false` turns it off.
- Requests to a health probe or the metrics scrape (`contract/routine.json`) no longer become traces or request metrics. `traceRoutine` (`FITA_TRACE_ROUTINE`) keeps them; `ignorePaths` (`FITA_IGNORE_PATHS`) adds paths.
- A console line written alone as JSON becomes the log's message, level and fields, and pino and bunyan records also take `message` and `severity` (`contract/log-lines.json`).
- Browser: every visit asks Fita (`GET /v1/browser`) what to pick up on its own. What the project chose in Fita for the console, unhandled errors, page views and Web Vitals wins over the code; what nobody chose follows the code. What the code sends (`info`, `captureError`, `track`) is never filtered.
- Redaction by field name (`contract/redact.json`, version 2) hides less, and `redact.allow` releases more:
  - `true`, `false` and a count of tokens (`hasPassword: true`, `prompt_tokens: 812`) now go out. To keep hiding one, name it in `redact: { fields: ['prompt_tokens'] }`.
  - CPF, CNPJ, card and CVV count as a whole word of the name: `card_number` and `cardNumber` are still hidden, and `discard` and `cardinality` go out.
  - `allow` lets any exact name through, credentials included, with a warning. Before, a credential's name there was ignored: **check your `allow` list before updating**, because a `password` or `token` in it now goes out in the clear. `Bearer …` and a JWT never do.

### Added

- `@fita-sh/edge`, for Cloudflare Workers, Vercel Edge and Deno: logs, errors, events and flags decided from the rules, through the request's `waitUntil`. An error that escapes `withFita` goes with the request's method, not its path.
- SvelteKit hooks in `@fita-sh/node`.
- The browser's half of the frameworks, in `@fita-sh/browser`: what SvelteKit, Nuxt and Next catch while rendering or navigating in the browser never escaped to the page, so it was never sent. `@fita-sh/browser/sveltekit` (the client `handleError`), `@fita-sh/browser/nuxt` (`fitaNuxt`, through Nuxt's `vue:error` and `app:error`) and `@fita-sh/browser/next` (`captureBoundaryError`, in `app/error.tsx` and `app/global-error.tsx`) send it once, as unhandled, with the route's template in place of the page's address. Answers the site chose (a 404) stay out, and so does the browser's copy of a Next server error, which the server sends.
- Nuxt in `@fita-sh/node`: `fitaNitro`, in a Nitro plugin, sends the errors Nitro catches with the method and the route, names the request by its route in the request duration, and with `user`, runs the request as that user; `fitaNuxtPage` gives it the page's route.
- `fita.withFields(fields, fn)`, and a trail of the request's last 50 steps (breadcrumbs) on its errors (`contract/breadcrumbs.json`); `breadcrumbs: false` turns it off. An outgoing request's URL goes without the query, and its path without what can be a secret (a webhook or bot path, a token, an e-mail, an id); `breadcrumbs: { fullPaths: true }` keeps the path whole.
- `ignoreErrors`, as in Sentry (`contract/ignore_errors.json`).
- `fita.span(name, fn, attributes)`, with `@fita-sh/node-tracing`.
- `wrapHandler`, in `@fita-sh/node/lambda`, for AWS Lambda and other platforms that freeze the process between calls.
- `fita.heartbeat(slug)` and `fita.withHeartbeat(slug, fn)`, for a heartbeat in Monitors that has the project-key option on.
- `fita.getBrowserFlags()`, `toHtmlJson` and the browser's `init({ bootstrap: { flags } })`, so a server-rendered page shows the right variant at once; only the flags Fita marks for the browser go, written so no value can break out of the page's `<script>`. `fita.getAllFlags()` gives every flag, for the server's own use.
- A warning at `init` when no release is set, outside development.
- Properties of the user, for the flag rules by property: `fita.identify(id, { properties: { plan: 'pro' } })` and, on the server, `fita.withUser(id, { properties }, fn)`, which lasts for the request and sends nothing. Before, a rule by property never matched. They only decide flags; those named in `keepProperties: ['plan']` (the tag's `data-keep-properties`) also go to Fita, which shows them on the person's page (`contract/person.json`).
- Flag rules by device: on the server, the device comes from the `User-Agent` of the request (`contract/devices.json`); `device` in the traits says another.
- `@fita-sh/node-tracing` warns when the app has a library in a major version its instrumentation doesn't support yet (mongodb 8, today): OpenTelemetry leaves its calls out of the traces without a word.

### Changed

- Flag rules in a shape this SDK doesn't know (a `schema` other than 1) are not used: the last rules it understood stay, or the app's fallback, with one warning (`contract/flag_rules.json`).
- Errors go several at a time (up to 20 requests on the server, 4 on a device). Fita answers an error once it is stored, about a second later, and one at a time a burst was lost when the process ended (`contract/sending.json`).
- The address of an outgoing request goes to its span with the path cleaned as in the breadcrumbs: a webhook or bot path, a token, an e-mail or an id in it becomes `[redacted]`. `breadcrumbs: { fullPaths: true }` keeps it whole. The path of the requests the app receives stays.
- A BullMQ job continues the trace of the request that queued it.
- Next: the request duration carries the route Next matched (`/orders/[id]`), read from what `next start` keeps on the request. Before, Next's requests had no route.
- With `@fita-sh/node-tracing`, the request's span carries the route the framework gave (SvelteKit, Nuxt, Fastify, Koa, Hono, Next), so the trace goes by its route and not only by its method.

### Fixed

- Only the instrumented modules are wrapped, so SvelteKit apps answer with tracing on.
- SvelteKit: `fitaHandleError` without the app's own hook printed nothing; it now prints the error's stack, as SvelteKit's hook does.
- A probe's spans are dropped by span, never by trace id: a made-up `traceparent` no longer hides later requests.
- Browser: Fita's answer is applied even when one of its parts fails to apply.
- Browser: a breadcrumb's URL path goes without what can be a secret, as on the server: a webhook or bot path whole (Slack, Discord, Telegram, Teams), and a segment that looks like a token, a key, an e-mail or an id, on the site or outside it.
- Session replay page patterns are matched without a regular expression, so a pattern full of `*` can't freeze the page, and a path longer than 2,048 characters is not recorded.
- Next: `fita` was off inside the routes when the bundler copied the package into them. There is one client per process and version, whatever the number of copies.
- Browser: an error sent less than a second before the page went away (a click to another page, the tab closed) arrived twice. Chromium rejects the request still waiting for Fita's answer as the page leaves, and still delivers it because it has `keepalive`; the SDK took the rejection for a failure and sent it again on `pagehide`. A `keepalive` request without an answer now waits a task before going back to the queue: on a page that left, nothing runs after it, and on a page that stayed it is tried again as before.

## [0.2.0] - 2026-12-20

### Breaking

- None.

### Added

- Session replay records only where you choose: `replay({ pages, ignorePages })`, and the tag's `data-replay-pages` and `data-replay-ignore-pages`, with `*` for any stretch. The lists chosen in Fita apply too.

## [0.1.0] - 2026-12-20

### Added

- The first version: `@fita-sh/node` (logs, errors, metrics, events and flags decided on the server), `@fita-sh/node-tracing` (traces through OpenTelemetry), `@fita-sh/browser` (Analytics, errors, logs, Web Vitals and flags, with the project's public key) and `@fita-sh/browser-replay` (session replay).
