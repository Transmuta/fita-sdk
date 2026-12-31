# Changelog

All notable changes to this line of packages. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the versions follow the promise in [docs/versioning.md](../docs/versioning.md): a patch never changes what an app relies on; while in 0.x, a minor version may, and says so under **Breaking**.

## [0.2.1] - 2026-12-31

### Fixed

- A log or an error with the same bracketed list of a database driver repeated thousands of times is searched in time that grows with its size, and not with the square of it.

## [0.2.0] - 2026-12-31

Never published on NuGet: everything below arrives with 0.2.1.

### Breaking

- `builder.AddFitaTracing()`: the `traceparent` no longer goes in every outgoing call, only to the addresses in the new `TracePropagationTargets` (`FITA_TRACE_PROPAGATION_TARGETS`), and to none by default: the trace's id was going to every company the app calls. **To keep a trace whole across your services, name them.** With `.AddFita()` in the app's own OpenTelemetry, nothing changes.
- Redaction by field name (`contract/redact.json`, version 2) hides less, and `Redact.Allow` releases more:
  - `true`, `false` and a count of tokens (`hasPassword = true`, `prompt_tokens = 812`) now go out. To keep hiding one, name it in `Redact.Fields`.
  - CPF, CNPJ, card and CVV count as a whole word of the name: `card_number` and `cardNumber` are still hidden, and `discard` and `cardinality` go out.
  - `Redact.Allow` lets any exact name through, credentials included, with a warning. Before, a credential's name there was ignored: **check your list before updating**, because a `password` or `token` in it now goes out in the clear. A `Bearer …` and a JWT never do.
- Logs are capped in bursts, at 10,000 every 5 s, counting warnings and errors apart from the rest. What goes over is dropped, and one `fita.dropped` warn log says how many. `Burst` changes it, and `Burst.Max = 0` turns it off.
- Requests to a health probe or the metrics scrape, and a GET of a static file, no longer become traces or points of the request duration (`contract/routine.json`, `contract/static-assets.json`). `TraceRoutine` and `IgnoreStaticAssets = false` keep them; `IgnorePaths` adds paths.
- A message that is a line of JSON, through `ILogger`, Serilog or NLog, becomes the log's message, level and fields (`contract/log-lines.json`).
- The same exception captured twice goes once, and the second call answers the first one's id.
- `FlagsInterval` goes from 1 s to 1 h.

### Added

- `Fita.WithFields(fields)`, and the request's last 50 steps (logs and `HttpClient` calls) on its errors; `Breadcrumbs = false` turns them off. The address of a call goes without the query and without what can be a secret in the path; `BreadcrumbFullPaths` keeps the path.
- `Traits`, in `Fita.Identify(id, traits)` and `Fita.WithUser(id, traits)`: with the properties of the user, for the flag rules by property, which never matched before. They only decide flags; the ones named in `KeepProperties` go to Fita.
- Flag rules by device: from the request's `User-Agent`, or from `Traits.Device`.
- `Fita.Span(name, fn, attributes)`.
- `Fita.Heartbeat(slug)` and `Fita.WithHeartbeat(slug, fn)`, for a heartbeat in Monitors that has the project-key option on.
- `Fita.WrapHandler` and `Fita.RunHandler`, for AWS Lambda and other platforms that freeze the process between calls.
- `Fita.GetBrowserFlags()` with `Fita.ToHtmlJson`, so that a server-rendered page shows the right variant at once, and `Fita.GetAllFlags()`, for the server's own use.
- `IgnoreErrors` and `IgnoreErrorPatterns`.
- `Fita.Error("payment failed", exception)`: an exception in place of the fields goes as `error`, with its stack and cause.
- The code and names a database driver or a socket puts on an exception go as fields of it (`error.code`, `error.constraint`, `error.table`…), also from what caused it.
- The errors inside an `AggregateException` go with it, once each.
- An error that escapes from a `BackgroundService` is sent, as unhandled.
- `AddFitaTracing` also listens to Npgsql, MySqlConnector, MongoDB.Driver, RabbitMQ.Client and MassTransit.
- Warnings: a call before `Fita.Init`, no release outside development, and each option with a wrong value.

### Changed

- An error that escapes from a request carries its method and the route's template, and an event tracked there goes with the route as its page.
- An error caught outside a `WithUser` or `WithFields` goes with the user and the fields of where it was thrown.
- Errors go up to 20 at a time. One at a time, a burst was lost when the process ended.
- The address of an outgoing request goes to its span with the path cleaned as in the steps.
- Flag rules in a format this version does not know are not used: the last ones stay, or the fallback.
- The exposure of a flag goes once per flag, user and variant.
- `Fita.CaptureError(null)` arrives as `No error was given (null)`. Before, it was lost.

### Fixed

- The password in a connection address (`postgres://…`) or a connection string (`Password=…;`, `Pwd=…`) and the values of the row a database quotes in its error (`Key (email)=(…)`, `Duplicate entry '…'`; Postgres, MySQL, SQLite, SQL Server, Oracle, MongoDB and Redis) become `[redacted]` in every text, plain logs included, and the rest of the sentence stays. So do the values the app wrote by hand, numbers included, in a statement that a library repeats in its error, wherever it is in the text, and in the statement Entity Framework and Npgsql log: the statement stays. In a step, it happens before the text is put in one line and cut. No option lets them through (`contract/driver_text.json`).
- `Bearer …`, a JWT and the value of a secret field or parameter go whole when they are inside a statement, in a log, a step, an error and a span's query, with a terminal's colour around the token too. A word of 16 characters or more with letters and digits under a secret name is hidden after a space as well (`api_key: 8S-4932-…`, `token = 8f3a…`).
- The queries a library logs in debug lose their values and keep the query, on the logs and on the steps of an error: Entity Framework Core's, also with `EnableSensitiveDataLogging` (the parameters, the query as it is in the code, the property that changed and the keys), Npgsql's, and the ones of other languages that arrive in a text. They are recognized by their shape, by the field beside them (`sql`, `query`) or by the logger; how long the query took stays. In a text or an error of MySQL or MariaDB, what is between double quotes in a statement is a value too. An unusual space (a no-break one, U+FEFF) no longer hides a secret or a value from the redaction.
- The commands MongoDB's driver logs at debug lose their values, in a text and in the fields `Command` and `Reply`, and on the steps of an error: the command, the collection and the names of the fields stay, and a document the driver cut goes whole (`contract/command_log.json`). A statement with words between its verb and its table (`UPDATE OR IGNORE`, `DELETE FROM ONLY`, `REPLACE LOW_PRIORITY INTO`), a join before the `SET` or a `MERGE` is recognized as one too.
- A parameter with a secret name (`token=…`) after the byte order mark (`\ufeff`) is hidden too, and U+0085 no longer ends its value: before, the value left the app.
- `FitaSh.Tracing`: the values in the query of a database span (`db.query.text`, `db.statement`) become `?`, whatever instrumentation made the span, and in the span's name when it repeats the query. A MongoDB command keeps its fields, and a Redis command only its name and the start of the key (`GET session:?`). A command of Redis or MongoDB that does not exist is what somebody sent, and becomes `?` too, also in `db.operation.name` and in the span's name.
- Postgres's `DETAIL`, which holds the row's values (`Key (email)=(ana@…) already exists`), left the app in the error's message, its stack, the logs that repeat them (EF Core's) and the span's exception event, when the connection had `Include Error Detail=true`.
- `ILogger`: an object in a message (`"login {@Login}"`) went out unredacted in the text; the field was right.
- A flag with a rule by cohort no longer counts the exposure before Fita says the user's cohorts.
- `WithUser` with `""`, `"undefined"` or `"null"` is nobody, and `Identify` sends nothing for them. Before, every visitor became one user.
- A query (`IQueryable`) among a log's fields is not run: it goes as `[query]`.

## [0.1.0] - 2026-12-20

### Added

- The first version: `FitaSh` (logs, errors, metrics, Analytics and Flags), with `FitaSh.AspNetCore`, `FitaSh.Extensions.Logging`, `FitaSh.Serilog`, `FitaSh.NLog` and `FitaSh.Tracing`.
