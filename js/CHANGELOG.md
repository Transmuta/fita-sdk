# Changelog

All notable changes to `@fita-sh/node`, `@fita-sh/node-tracing`, `@fita-sh/browser`, `@fita-sh/browser-replay` and `@fita-sh/edge`, which go out together with the same version (`@fita-sh/react-native` keeps [its own](packages/react-native/CHANGELOG.md)). The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the versions follow the promise in [docs/versioning.md](../docs/versioning.md): a patch never changes what an app relies on; while in 0.x, a minor version may, and says so under **Breaking**.

## [0.3.0] - 2026-12-31

### Breaking

- Framework errors carry the route's template, not the request's path (`/orders/:id`, not `/orders/7`): Express (with where the router is mounted), Nest, Fastify, Koa with `@koa/router`, Hono, Next, and SvelteKit's route id. A path segment can hold a token or an email. Where the route can't be known, the error goes with the method only; add the address as a field if you need it.
- Logs are capped in bursts, by default at Logtail's 10,000 per 5 s, counting warnings and errors apart from the rest. What goes over is dropped, and one `fita.dropped` warn log says how many. `burst: { max, periodMs }` changes it and `burst: false` turns it off.
- Requests to a health probe or the metrics scrape (`contract/routine.json`) no longer become traces or request metrics. `traceRoutine` (`FITA_TRACE_ROUTINE`) keeps them; `ignorePaths` (`FITA_IGNORE_PATHS`) adds paths.
- A GET to a static file (a script, a style, a font, an image, `favicon.ico`, `robots.txt`) or to a framework's build (`/_app/immutable/`, `/_app/version.json`, `/_next/static/`, `/_nuxt/`) no longer becomes a trace or a point of the request duration, as @sentry/node's `ignoreStaticAssets` (`contract/static-assets.json`). `ignoreStaticAssets: false` (`FITA_IGNORE_STATIC_ASSETS=false`) keeps them.
- Frames in Nitro's runtime chunk (`.output/server/chunks/nitro/`) are no longer the app's code (`in_app`), as `node_modules`: a Nuxt error groups by the app's own lines, and issues that were split by the path through Nitro become one.
- A console line written alone as JSON becomes the log's message, level and fields, and pino and bunyan records also take `message` and `severity` (`contract/log-lines.json`).
- Browser: every visit asks Fita (`GET /v1/browser`) what to pick up on its own. What the project chose in Fita for the console, unhandled errors, page views and Web Vitals wins over the code; what nobody chose follows the code. What the code sends (`info`, `captureError`, `track`) is never filtered.
- Redaction by field name (`contract/redact.json`, version 2) hides less, and `redact.allow` releases more:
  - `true`, `false` and a count of tokens (`hasPassword: true`, `prompt_tokens: 812`) now go out. To keep hiding one, name it in `redact: { fields: ['prompt_tokens'] }`.
  - CPF, CNPJ, card and CVV count as a whole word of the name: `card_number` and `cardNumber` are still hidden, and `discard` and `cardinality` go out.
  - `allow` lets any exact name through, credentials included, with a warning. Before, a credential's name there was ignored: **check your `allow` list before updating**, because a `password` or `token` in it now goes out in the clear. `Bearer …` and a JWT never do.

- `@fita-sh/node-tracing`: the `traceparent` no longer goes in every outgoing call, only to the addresses in the new `tracePropagationTargets` (`FITA_TRACE_PROPAGATION_TARGETS`), and to none by default: the trace's id was going to every company the app calls. **To keep a trace whole across your services, name them** (`['api.example.com', '*.internal.example']`), or `['*']` for what it did before. A job in a queue continues the trace as before.
- `flagsIntervalMs` goes from 1 s to 1 h. `0`, `NaN` and `Infinity` made hundreds of requests a second.

### Added

- Browser: `burst` (at most 10,000 logs per 5 s by default, and one log says how many were dropped; `false` turns it off) and `ignoreErrors` (errors never sent, by a text or an expression), as in Node.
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
- The code and names a driver puts on an error go as fields of it (`error.code`, `error.constraint`, `error.table`…), also from what caused it. Never what holds a row's values (pg's `detail`, mysql2's `sql`) or a request.
- `fita.error('payment failed', err)`: an error in place of the fields goes as `error`, with its stack and cause. Before, it was lost.
- A warning when a call comes before `fita.init`: what it gave was lost in silence.

### Changed

- SvelteKit: the `user` of `fitaHandle` is read when the request first needs the user (a log, an error, an event, a flag) and once more at its end, so `fitaHandle` goes first in `sequence`, before the app's `handle` that reads the session, as `sentryHandle` does. Before, read at the start, it got no user in the README's order. It may also return a promise, awaited before the request goes on. Nuxt's `fitaNitro` reads a value the same way.
- SvelteKit's hooks take SvelteKit's types: `fitaHandle` fits `Handle` with the app's `App.Locals`, and `fitaHandleError` (server and browser) takes and returns the type of the app's own `handleError` (`HandleServerError`, `HandleClientError`), as `handleErrorWithSentry` does. `fitaNitro` takes Nitro's `NitroApp`, and its `user` gets h3's `H3Event`.
- An event tracked on the server goes with the request's route as its page (`/orders/[id]`), never the address. Before, it had none, and Fita showed `/`.
- Flag rules in a shape this SDK doesn't know (a `schema` other than 1) are not used: the last rules it understood stay, or the app's fallback, with one warning (`contract/flag_rules.json`).
- Errors go several at a time (up to 20 requests on the server, 4 on a device). Fita answers an error once it is stored, about a second later, and one at a time a burst was lost when the process ended (`contract/sending.json`).
- The address of an outgoing request goes to its span with the path cleaned as in the breadcrumbs: a webhook or bot path, a token, an e-mail or an id in it becomes `[redacted]`. `breadcrumbs: { fullPaths: true }` keeps it whole. The path of the requests the app receives stays.
- A BullMQ job continues the trace of the request that queued it.
- Next: the request duration carries the route Next matched (`/orders/[id]`), read from what `next start` keeps on the request. Before, Next's requests had no route.
- With `@fita-sh/node-tracing`, the request's span carries the route the framework gave (SvelteKit, Nuxt, Fastify, Koa, Hono, Next), so the trace goes by its route and not only by its method.
- The exposure of a flag goes once per flag, user **and variant**: a user whose variant changed counts in the new one too.

### Fixed

- The password in a connection address (`postgres://shop:password@db/shop`) and the values of the row a database quotes in its error (`Key (email)=(…)`, `Duplicate entry '…'`, Drizzle's and knex's too) become `[redacted]` in every text, plain logs included. No option lets them through (`contract/driver_text.json`).
- The values written by hand in a statement that a library repeats in its error (knex, Drizzle, SQLAlchemy, Spring, jOOQ, Hibernate, MyBatis, Laravel, Ruby's sqlite3 and Java's Postgres driver) become `[redacted]` too: texts, numbers and dollar quotes, wherever the statement is in the text, the stack included; the statement stays.
- `Bearer …`, a JWT and the value of a secret field or parameter go whole when they are inside a statement, in a log, a breadcrumb, an error and a span's query, with a terminal's colour around the token too. A word of 16 characters or more with letters and digits under a secret name is hidden after a space as well (`api_key: 8S-4932-…`, `token = 8f3a…`).
- The queries an ORM logs in debug lose their values and keep the query: Drizzle, knex, Prisma, Sequelize and TypeORM, and the ones of other languages that arrive in a text (Rails, Django, SQLAlchemy, Ecto, GORM, EF Core, Hibernate, Laravel). Recognized by their shape, or by the log's `logger`; `params`, `bindings` and the like beside a query become `[redacted]`, and how long it took stays (`query_logs` and `items` in `contract/driver_text.json`). A whole statement alone in a log loses the values written in it too.
- The commands MongoDB's drivers log at debug lose their values, in a text and in the fields `command` and `reply`: the command, the collection and the names of the fields stay, and a document the driver cut goes whole (`contract/command_log.json`).
- Mongoose's `debug` loses its values too (`Mongoose: people.insertOne({ name: ? }, {})`), and so do its arguments when `debug` is a function that gives them to a logger as fields: a collection and a `method` with one of MongoDB's operations. Arguments that can't be read to their end go whole.
- In a text or an error of MySQL or MariaDB, what is between double quotes in a statement is a value, and goes. So it is when the table's name is between backticks, and in GORM's log.
- A JSON or an inspect with a query and its parameters, written in a text (`query {"sql":"select … = ?","bindings":["ana"]}`), loses the parameters and the values in the query. So does a log whose message is a query and whose fields are numbered, or a list in `context`, as Laravel's.
- The statement SQLite writes in the line after its error, the value pgx could not encode, and Python's `'…' does not appear to be an IPv4 or IPv6 address` become `[redacted]`.
- `decode=1.5ms`, in Ecto's log, is a time and stays.
- A value that has in it what an ORM writes before a query (`[0.1ms] [rows:1] `, `QUERY OK`, `(0.001) `) no longer makes the redaction start there and leave what comes before it.
- A list of parameters with no quotes after a query (`… = ? args: [ana@example.com, 41]`), Hibernate 5's slow query, and EF Core's parameters cut in the middle or with the end mark in a value become `[redacted]`.
- A group hidden by two rules no longer brings back a piece of itself.
- More of what databases repeat: MongoDB's `failingDocumentId` and `consideredValue`, MySQL's `value is out of range in '…'`, a JSON Postgres could not read, asyncpg's parameter, and Go's `statement: Error 1062 …`.
- An unusual space (a no-break one, U+FEFF, U+0085) no longer hides a secret from the redaction: `Bearer\u00a0…`, `{token\u00a0:…}`, `password=true\ufeff…`.
- More sentences that quote a value become `[redacted]`: MySQL's and Postgres's about a variable, an XPath, a time zone or a text search, SQLite's about a column or a JSON path, MongoDB's about a conversion or an operator, Redis's about a command it doesn't know, and the object Prisma shows in a call it refuses.
- `@fita-sh/node-tracing`: the values in the query of a database span (`db.query.text`, `db.statement`) become `?`, whatever instrumentation made the span. A MongoDB command keeps its collection and its fields, and a Redis command only its name and the start of the key (`GET session:?`). A command that Redis or MongoDB doesn't have becomes `?` in the query, in the span's name and in `db.operation.name`. The names, the `$1` and the rest of the query stay.
- A log kept as a breadcrumb is hidden before it is joined in one line and cut at 300 characters. Before, half of a password in an address could be left at the cut.
- Browser: `identify(undefined)` sends nothing (it made a user called "undefined"), `fita.error('failed', err)` carries the error, and a `tracePropagationTargets` of `https://api.example.com` no longer matches `https://api.example.com.other.site`.
- `fita.withHeartbeat` and `fita.span` wait for a query that only runs when awaited (knex, Prisma, Mongoose). Before, the heartbeat said `ok` before the job ran, even when it then failed, and the span measured nothing.
- `withUser(undefined, fn)`, with nobody signed in, runs `fn` with no user, and `identify(undefined)` sends nothing. Before, every visitor became one user called "undefined" (`contract/person.json`, `ids`).
- A flag with a rule by cohort no longer counts the exposure before Fita says the user's cohorts: it counted in the variant the user was about to leave.
- The errors inside an `AggregateError` go with it, and give it a message when it has none: a database that is down arrived as an error with no text. The cause of an error in a log's field goes too.
- `captureError(undefined)` and `Promise.reject()` with no reason arrive as `No error was given`, and not as a blank error.
- Each wrong value in `batch`, `burst` and `ignoreErrors` has its own warning; only the first one showed.
- Nuxt in the browser: a computed that throws while rendering, which Vue evaluates again on its way to the error page, went as two errors and two issues. The second, broken at the same line within a second, goes no more.
- SvelteKit: a `user` function that returned a promise ran the request as the user `[object Promise]`.
- The READMEs: Next's `instrumentation.ts` failed `next build`'s type check, and is now typed with `Instrumentation.onRequestError`; SvelteKit's tracing needs `@opentelemetry/api` installed in the app (with pnpm, the server stopped with `tracing_api_missing`); Nuxt's `plugins/fita.server.ts`, written as an arrow that returns the call, failed Nuxt's type check (`nuxtApp`'s type comes from what the plugins return), and is now a body; the browser's `host`, `service` and `release`, and where `fita.init` goes in SvelteKit and Next.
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
