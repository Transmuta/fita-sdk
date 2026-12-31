# Changelog

All notable changes to this line of packages. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the versions follow the promise in [docs/versioning.md](../docs/versioning.md): a patch never changes what an app relies on; while in 0.x, a minor version may, and says so under **Breaking**.

## [0.2.0] - 2026-12-31

### Breaking

- `fita-tracing`: the `traceparent` no longer goes in every outgoing HTTP call, only to the addresses in the new `tracePropagationTargets` (`FITA_TRACE_PROPAGATION_TARGETS`, `fita.trace-propagation-targets`), and to none by default. **To keep a trace whole across your services, name them** (`"api.example.com"`, `"*.internal.example"`), or `"*"` for what it did before. It covers `FitaTracing.start()`, OpenTelemetry's autoconfiguration, the javaagent and Spring Boot; an app that builds OpenTelemetry itself keeps its own propagator, unless it puts `FitaTracing.propagator(...)` around it.
- Redaction by field name (`contract/redact.json`, version 2) hides less, and `RedactOptions.allow` releases more:
  - `true`, `false` and a count of tokens (`hasPassword: true`, `prompt_tokens: 812`) now go out. To keep hiding one, name it in `RedactOptions.fields`.
  - CPF, CNPJ, card and CVV count as a whole word of the name: `card_number` is still hidden, and `discard` and `cardinality` go out.
  - `allow` lets any exact name through, credentials included, with a warning. Before, a credential's name there was ignored: **check your `allow` list before updating**, because a `password` or `token` in it now goes out in the clear. `Bearer …` and a JWT never do.
- Requests to a health probe or the metrics scrape (`contract/routine.json`), and a GET to a static file (`contract/static-assets.json`), no longer become traces or request metrics. `traceRoutine(true)` and `ignoreStaticAssets(false)` keep them.
- Logs are capped in bursts, 10,000 per 5 s by default, counting warnings and errors apart from the rest. What goes over is dropped, and one `fita.dropped` warn log says how many. `burst(max, period)` changes it, and `burst(false)` turns it off.
- A log line written alone as a JSON object becomes the log it describes, with its message, level and fields (`contract/log-lines.json`).
- `flagsInterval` goes from 1 s to 1 h; a value outside becomes the limit, with a warning.
- `Fita.info("x", null)`, with a literal `null`, no longer compiles, because it fits both the fields and the new error (the same in `debug`, `warn` and `error`): call `Fita.info("x")`. What is already compiled keeps working.
- A checked exception a Kotlin body throws inside a task of `Fita.wrap` comes out as it is, and no longer inside an `UndeclaredThrowableException`.

### Added

- `Fita.withFields(fields, body)`, and the last 50 steps of the request on its errors (`contract/breadcrumbs.json`): its logs and its outgoing calls, without the query and without what can be a secret in the path. `Fita.wrap(HttpClient)` gives the JDK's client that becomes steps.
- `Fita.span(name, attributes, body)`, with `fita-tracing`, and `FitaTracing.propagator` and `FitaTracing.use` for an app that builds OpenTelemetry itself.
- `Fita.heartbeat(slug)` and `Fita.withHeartbeat(slug, job)`, for a heartbeat in Monitors that accepts the project's key.
- `Fita.getAllFlags`, `Fita.getBrowserFlags` and `Fita.toHtmlJson`, for a page that starts with the right variants.
- `FitaLambda.handle`, for AWS Lambda, with no AWS library.
- An error in place of a log's fields: `Fita.error("payment failed", e)`.
- The traits of the user in `withUser` (`email`, `company`, `properties`, `device`) and `properties` in `identify`, for the flag rules by property, and flag rules by device, from the `User-Agent` of the request.
- The options `ignoreErrors`, `burst`, `breadcrumbs`, `breadcrumbsFullPaths`, `keepProperties`, `ignorePaths`, `traceRoutine`, `ignoreStaticAssets` and `tracePropagationTargets`, and all of them, with `fita.buffer-bytes`, as properties in Spring Boot.
- The code and the names a driver puts on an error go as its fields (`error.code`, `error.constraint`, `error.table`…), also from what caused it.
- The errors gathered in one go with it: `getSuppressed()`, and the `getNextException()` of an `SQLException`.
- An error a framework caught carries the request's method and the route's template, never the address.
- `fita-spring-boot-starter`: the calls of `RestTemplate`, `RestClient` and `WebClient` as steps, the error of a `@Scheduled` method, and `FitaReactor`, for a `Mono` or a `Flux`.
- `fita-ktor`: `withUser` with traits, `withFields`, `span` and `withHeartbeat` for `suspend` bodies, and the rest of the new API.
- Warnings for a call before `Fita.init`, for no release outside development, and for each wrong value of an option.

### Changed

- The exposure of a flag goes once per flag, user **and variant**, and for a rule by cohort only after Fita says the user's cohorts.
- Errors go up to 20 at a time. One at a time, a burst was lost when the process ended (`contract/sending.json`).
- An event tracked in a request goes with its route as the page.
- The address of an outgoing call goes to its span with the path cleaned as in the steps.
- `captureError` of an error already sent returns the id it went with; before, `null`.
- Flag rules in a shape this SDK does not know are not used: the last ones stay, with one warning.

### Fixed

- The password in a connection address (`postgres://…`, and JDBC's own for SQL Server and Oracle) and the values of the row a database quotes in its error (`Key (email)=(…)`, `Duplicate entry '…'`; Postgres, MySQL, SQLite, SQL Server, Oracle, MongoDB, Redis and H2) become `[redacted]` in every text, plain logs included, and the rest of the sentence stays. So do the values the app wrote by hand, numbers included, in a statement that a library repeats in its error, wherever it is in the text (Spring, jOOQ, Hibernate, MyBatis, the Postgres driver), in Hibernate's HQL and the pieces of it its parser quotes, and in H2's own copy of the statement: the statement stays. In a step, it happens before the text is put in one line and cut. No option lets them through (`contract/driver_text.json`).
- `Bearer …`, a JWT and the value of a secret field or parameter go whole when they are inside a statement, in a log, a step, an error and a span's query, with a terminal's colour around the token too. A word of 16 characters or more with letters and digits under a secret name is hidden after a space as well (`api_key: 8S-4932-…`, `token = 8f3a…`).
- The queries a library logs in debug lose their values and keep the query, on the logs and on the steps of an error: Hibernate 5, 6 and 7 (the SQL and the HQL, the parameters, the rows, the entities and the statistics), Spring JDBC, MyBatis, jOOQ and p6spy, and the ones of other languages that arrive in a text. They are recognized by their shape, by the field beside them (`sql`, `query`) or by the logger; how long the query took stays. In a text or an error of MySQL or MariaDB, what is between double quotes in a statement is a value too. An unusual space (a no-break one, U+FEFF) no longer hides a secret or a value from the redaction.
- The commands MongoDB's driver logs at debug lose their values, in a text and in the fields `command` and `reply`, and on the steps of an error: the command, the collection and the names of the fields stay, and a document the driver cut goes whole (`contract/command_log.json`). A statement with words between its verb and its table (`UPDATE OR IGNORE`, `DELETE FROM ONLY`, `REPLACE LOW_PRIORITY INTO`), a join before the `SET` or a `MERGE` is recognized as one too.
- A parameter with a secret name (`token=…`) after every space beyond ASCII, as the one of `&nbsp;`, is hidden too: before, the value left the app.
- `fita-tracing`: the values in the query of a database span (`db.query.text`, `db.statement`) become `?`, whatever instrumentation made the span, and in the span's name when it repeats the query. A MongoDB command keeps its fields, and a Redis command only its name and the start of the key (`GET session:?`). A command of Redis or MongoDB that does not exist is what somebody sent, and becomes `?` too, also in `db.operation.name` and in the span's name.
- A Postgres error goes without what the driver adds to its message, the row's values (`Detail: Key (email)=(…)`), also in what caused it and in the span.
- `withUser` and `identify` with the text of nobody (`"null"`, `""`) no longer make one user of every visitor.
- `captureError(null)` arrives as `No error was given`; before, nothing was sent.
- An error caught outside `withUser` or `withFields`, or that came out of a `CompletableFuture`, still carries the user and the fields of the block it left.
- `fita-spring-boot-starter`: the error of a `Callable` or a `DeferredResult` that becomes a 5xx is sent; before, it was lost.

## [0.1.0] - 2026-12-20

### Added

- The first version: `fita` (logs, errors, metrics, Analytics and Flags, with no dependencies), `fita-tracing`, and the Logback, Log4j 2, Ktor and Spring Boot packages.
