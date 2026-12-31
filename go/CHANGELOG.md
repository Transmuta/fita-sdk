# Changelog

All notable changes to this line of packages. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the versions follow the promise in [docs/versioning.md](../docs/versioning.md): a patch never changes what an app relies on; while in 0.x, a minor version may, and says so under **Breaking**.

## [0.2.0] - 2026-12-31

### Breaking

- Redaction by field name (`contract/redact.json`, version 2) hides less, and `RedactOptions.Allow` releases more:
  - `true`, `false` and a count of tokens (`hasPassword: true`, `prompt_tokens: 812`) now go out. To keep hiding one, name it in `RedactOptions{Fields: []string{"prompt_tokens"}}`.
  - CPF, CNPJ, card and CVV count as a whole word of the name: `card_number` and `cardNumber` are still hidden, and `discard` and `cardinality` go out.
  - `Allow` lets any exact name through, credentials included, with a warning. Before, a credential's name there was ignored: **check your `Allow` list before updating**, because a `password` or `token` in it now goes out in the clear. `Bearer …` and a JWT never do.
- `tracing.Start`: the `traceparent` no longer goes in every outgoing HTTP call of the app's instrumentation (`otelhttp`), only to the addresses in the new `TracePropagationTargets` (`FITA_TRACE_PROPAGATION_TARGETS`), and to none by default: the trace's id was going to every company the app calls. **To keep a trace whole across your services, name them** (`[]string{"api.example.com", "*.internal.example"}`), or `"*"` for what it did before. The app's queues keep it, and so does an app with a propagator of its own. `fitahttp.Client("api.example.com")` still names an address for that client alone.
- Requests to a health probe or the metrics scrape (`contract/routine.json`) no longer become traces or request metrics. `TraceRoutine` (`FITA_TRACE_ROUTINE`) keeps them; `IgnorePaths` (`FITA_IGNORE_PATHS`) adds paths.
- A GET to a static file (`contract/static-assets.json`) no longer becomes a trace or a point of the request duration. `TraceStaticAssets` (`FITA_IGNORE_STATIC_ASSETS=false`) keeps them.
- Logs are capped in bursts, by default at 10,000 per 5 s, counting warnings and errors apart from the rest. What goes over is dropped, and one `fita.dropped` warn log says how many. `Burst{Max, Period}` changes it and `Burst{Disabled: true}` turns it off.
- `FlagsInterval` goes from 1 s to 1 h: one outside is brought to the nearest end, with a warning.
- `fita.CaptureError(ctx, nil, …)` sends an error that says `No error was given (nil)`, as every SDK of Fita does. Before, it sent nothing: keep the `if err != nil` around it.
- `fita.Traits` has a map in it (`Properties`) and is no longer comparable with `==`, and `fita.WithUser` takes optional traits: a call stays the same, and an interface or a variable with the type of the function needs the new one (`func(context.Context, string, ...fita.Traits) context.Context`).

### Added

- `fita.WithFields`, and a trail of the request's last 50 steps (breadcrumbs) on its errors (`contract/breadcrumbs.json`), with the outgoing calls of `fitahttp.Client` and `fitahttp.Transport`. `Breadcrumbs{Disabled: true}` turns it off, and `Breadcrumbs{FullPaths: true}` keeps the paths whole.
- What the app knows of the user, for the flag rules by property, company, email and device: `fita.WithUser(ctx, id, fita.Traits{…})`, and `Properties` and `Device` in `fita.Traits`. Before, a rule by property never matched. The properties named in `KeepProperties` also go to Fita. The device comes from the request's `User-Agent` (`contract/devices.json`).
- `fita.Heartbeat` and `fita.WithHeartbeat`, for a heartbeat in Monitors that accepts the Sentry check-in (`contract/heartbeats.json`).
- `fita.Span`, a span of the app's own without importing OpenTelemetry.
- `fita.WrapHandler`, for AWS Lambda and other platforms that freeze the process between calls.
- `fita.AllFlags`, `fita.BrowserFlags` and `fita.HTMLJSON`, for a page that starts with the flags already decided.
- `IgnoreErrors` and `IgnoreErrorPatterns`, as in Sentry (`contract/ignore_errors.json`).
- The code and the names that the system or a database driver put on an error go as fields of it (`error.code`, `error.constraint`, `error.table`…), also from what caused it: pgx, lib/pq, go-sql-driver, the `net` and `os` packages and the AWS SDK. Never what holds a row's values (pgx's `Detail`).
- `fita.Err(err)`, an error as the fields of a log.
- Warnings for a call before `fita.Init`, for no release (outside development) and for each wrong option.
- A line written alone as JSON through `log` or `slog` becomes the log's message, level and fields (`contract/log-lines.json`).

### Changed

- An error carries the method and the template of the route of its request (`/orders/{id}`), never the address, and so does an event tracked in it, as its page.
- An error in a log's field goes with its causes, the errors a group gathers and the driver's code. In `fitazap`, `zap.Error(err)` becomes an object (`error.message`, `error.name`) instead of a text: a search by `error` becomes one by `error.message`.
- `fitazerolog.Hook` writes the fields of `fita.WithFields` in the record, inside `fita`.
- Errors go up to 20 at a time (`contract/sending.json`): one at a time, a burst was lost when the process ended.
- The exposure of a flag goes once per flag, user **and variant**.
- Flag rules in a shape this SDK does not know are not used: the last ones it understood stay, with one warning (`contract/flag_rules.json`).
- The address of an outgoing call goes to its span with the path cleaned as in the breadcrumbs, also in the spans of `otelhttp`.

### Fixed

- The password in a connection address (`postgres://shop:password@db/shop`, also one with spaces that the address could not take) and the values a database quotes in its error (`Key (email)=(…)`, `Duplicate entry '…'`, `invalid input syntax for type integer: "…"`, the piece of the query in `at or near "…"`; Postgres, MySQL, SQLite, SQL Server, Oracle and MongoDB) become `[redacted]` in every text: plain logs, fields and their names, errors, steps and spans, whoever wrote them, also where the text was escaped (`\n`, `\"`). In a step, before it is cut. No option lets them through (`contract/driver_text.json`).
- The values written by hand in a statement that a library repeats in its error become `[redacted]` too: texts, numbers and dollar quotes, wherever the statement is in the text, the stack included. The statement stays.
- A value with U+0085 or U+001C to U+001F in it (`token=abc\u0085def`, a password in an address) is hidden whole, in the breadcrumbs too. Before, these characters ended the value and the rest went out. After a `Bearer` and an unusual space, a secret name (`Bearer\u00a0password: …`) keeps its value hidden, and so is what comes after the token in `Authorization:\u00a0Bearer\u00a0…`.
- The queries an ORM logs in debug lose their values and keep the query: GORM's logger (text, coloured and `slog`, on SQLite too, where it writes the values between double quotes), pgx's `tracelog`, and the ones of other languages that arrive in a text. Recognized by their shape, by the field (`sql`, `query`) or by the log's `logger`; `args`, `params` and the like beside a query become `[redacted]`, and how long it took stays. An object with a query turned into text (`{"sql":"…","args":[…]}`) loses them too, and a statement alone in a log, or in the line after SQLite's `no such table: …`, loses the values written in it. A `logger` field with an ORM's name (`gorm`) now stays in a log that comes from `slog` or zerolog.
- The commands MongoDB's drivers log at debug lose their values, in a text and in the fields `command` and `reply`: the command, the collection and the names of the fields stay, and a document the driver cut goes whole (`contract/command_log.json`).
- In a text or an error of MySQL or MariaDB, and in a statement that names its table between backticks, what is between double quotes in a statement is a value, and goes.
- More of what databases repeat goes too: MongoDB's `failingDocumentId` and `consideredValue`, MySQL's `value is out of range in '…'`, the value pgx could not encode, and `statement: Error 1062 …`.
- A secret with numbers in it, inside a statement or beside one, is hidden whole: `where a = Bearer 8S-4932-…`, a JWT, `api_key: 8S-4932-…`, a password in an address. Before, only its numbers went, and the rest went out. A long word with letters and digits under a secret name after a space (`api_key: 8f3a9c1d2e4b5a6f7081`) is hidden in any text, and so is a `Bearer` token after the colour of a terminal.
- An unusual space (a no-break one, U+FEFF, U+0085) no longer hides a secret, or a value of a statement, from the redaction: `Bearer\u00a0…`, `{token\u00a0:…}`, `where cpf =\u00a0…`.
- More sentences that quote a value become `[redacted]`: MySQL's and Postgres's about a variable, an XPath, a time zone or a text search, SQLite's about a column or a JSON path, MongoDB's about a conversion or an operator, Redis's about a command it doesn't know, and the object Prisma shows in a call it refuses.
- The query of a span (`db.query.text`, `db.statement`, and the span's name when it is the query) goes without the values written in it, whatever instrumentation made it: `where email = 'ana@example.com' and age > 30` goes as `where email = ? and age > ?`. SQL, MongoDB's and Elasticsearch's documents, and Redis commands: a MongoDB command keeps its collection and its fields, and a Redis one only its name and the start of the key (`GET session:?`). A command that Redis or MongoDB doesn't have becomes `?` in the query, in the span's name and in `db.operation.name`. In `fitasql`, before the text is cut.
- `fita.WithUser(ctx, fmt.Sprint(nil))` and `fita.Identify` with `""`, `null` or `<nil>` are nobody. Before, every visitor without a sign-in became one user called `<nil>`.
- A flag with a rule by cohort no longer counts the exposure before Fita says the user's cohorts, and the answer for a user is kept apart for each plan, company or device.
- The errors inside an `errors.Join` go all with it, up to 10. Before, the limit of 5 causes cut them.
- The values of a row that Postgres puts beside its message (`Key (email)=(ana@example.com)`) no longer reach Fita when the app writes them in the error's text (lib/pq's `ErrorWithDetail`, a `fmt.Errorf` with `err.Detail`), in the error, its causes, a log's field and the span.
- With Fita's processor added twice to a `TracerProvider` (a `tracing.Start` and a `tracing.SpanProcessor`), each span goes once.
- A sample rate out of range, or a variable that takes true or false with something else in it, is said in a warning.
- With a user or fields in `http.Server.BaseContext`, each request keeps its own user: the first request's user no longer reaches the others.

## [0.1.0] - 2026-12-20

### Added

- The first version: `fita.sh/go` (logs, errors, metrics, Analytics and Flags, with `fitahttp` and `fitasql`), `tracing`, and the zap, zerolog, gin and echo modules.
