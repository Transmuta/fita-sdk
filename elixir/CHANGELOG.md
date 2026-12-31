# Changelog

All notable changes to `fita_sh` and `fita_sh_tracing`, which go out together with the same version. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the versions follow the promise in [docs/versioning.md](../docs/versioning.md): a patch never changes what an app relies on; while in 0.x, a minor version may, and says so under **Breaking**.

## [0.2.0] - 2026-12-31

### Breaking

- Traces nobody asked for are left out by default: the passes of Oban's plugins (Stager, Cron, Pruner, Lifeline), a database query with no request or job behind it, and requests to a health probe or the metrics scrape (`contract/routine.json`), with everything inside them. The job itself stays. `trace_routine` (`FITA_TRACE_ROUTINE`) keeps them all; `ignore_paths` adds paths.
- A business rule that refused the request (Ash's `Invalid`) no longer marks the span as failed: it carries `refusal.type` and `refusal.message`. An exception below 500 (`Plug.Exception`) goes with its status, not as a 500.
- Without `FITA_RELEASE`, no release is sent (it used to send `RELEASE_VSN`, the project's fixed version), with one warning.
- A text logged alone as JSON becomes the log's message, level and fields, also with no `message` in it (`contract/log-lines.json`).
- Redaction by field name (`contract/redact.json`, version 2) hides less, and `redact: [allow: ...]` releases more:
  - `true`, `false` and a count of tokens (`has_password: true`, `prompt_tokens: 812`) now go out. To keep hiding one, name it in `redact: [fields: ["prompt_tokens"]]`.
  - CPF, CNPJ, card and CVV count as a whole word of the name: `card_number` is still hidden, and `discard` and `cardinality` go out.
  - `allow` lets any exact name through, credentials included, with a warning. Before, a credential's name there was ignored: **check your `allow` list before updating**, because a `password` or `token` in it now goes out in the clear. `Bearer …` and a JWT never do.
- The message of an exception no longer carries the data it quotes: the term of a `MatchError`, a `KeyError` or a `CaseClauseError` keeps its names and loses its values (the reason of an `{:error, reason}` stays), and a database error goes without the row, the query and the parameters, also in the text of a log. Put what you need in the fields of `capture_error`.
- Logs are capped in bursts, by default at 10,000 per 5 s, counting warnings and errors apart from the rest. What goes over is dropped, and one `fita.dropped` log says how many. `burst: [max: ..., period: ...]` changes it, and `burst: false` turns it off.
- A GET to a static file no longer becomes a trace or a point of the request duration (`contract/static-assets.json`). `ignore_static_assets: false` (`FITA_IGNORE_STATIC_ASSETS=false`) keeps it.
- An Oban job goes on in the trace of the request that queued it, instead of being a trace of its own. A dashboard or an alert that counts a job's traces by their root span has to look at the span instead.
- `flags_interval` goes from 1 s to 1 h; outside it, the limit applies, with a warning.

### Added

- `FitaSh.TelemetryMetrics`: the metrics the app already declares with `Telemetry.Metrics`, sent with no collector in between.
- `FitaSh.with_fields/2`, and the request's last 50 steps (breadcrumbs) on its errors: its logs, and its calls through Req, Finch and Tesla (`contract/breadcrumbs.json`). One trail per request, per LiveView event and per Oban job. `breadcrumbs: false` turns it off.
- `FitaSh.span/3`, with `fita_sh_tracing`.
- `FitaSh.heartbeat/3` and `FitaSh.with_heartbeat/2`, for a heartbeat in Monitors that accepts the Sentry check-in.
- `FitaSh.get_browser_flags/0` and `FitaSh.to_html_json/1`, so that a page rendered on the server shows the right variant at once, and `FitaSh.get_all_flags/0`, for the server's own use.
- `FitaSh.with_user/3`, with what the app knows about the user, and `properties` in `identify`, for the flag rules by property; `keep_properties` sends the ones it names. Rules by device, from the `User-Agent` of the request (`contract/person.json`, `contract/devices.json`).
- `ignore_errors`, as in Sentry (`contract/ignore_errors.json`).
- `trace_propagation_targets` (`FITA_TRACE_PROPAGATION_TARGETS`), with `FitaSh.Tracing.Req`, `FitaSh.Tracing.Tesla` and `FitaSh.Tracing.headers/1`, which put the `traceparent` in the calls to those addresses, and only to them.
- `FitaSh.Tracing.Oban.trace/1`, which puts the trace in the job, for one that runs in another node.
- The code and the names a database puts on an error go as its fields (`error.code`, `error.constraint`, `error.table`…).
- An exception in place of a log's fields: `FitaSh.error("payment failed", error)`.
- A warning for a call that comes before `FitaSh.init`, and one for each option with a wrong value.

### Changed

- An event goes with the route of the request as its page, and an error carries the route's template.
- Errors go up to 20 at a time: one at a time, a burst was lost when the app ended (`contract/sending.json`).
- The exposure of a flag goes once per flag, user **and variant**.
- Flag rules in a shape this SDK doesn't know (a `schema` other than 1) are not used: the last ones it understood stay, with one warning.
- The address of an outgoing call goes to its span with the path cleaned: a webhook's, a token, an email or an id becomes `[redacted]`.
- A log costs the app the same as before: a text with nothing to hide is read only once.

### Fixed

- The password in a connection address (`postgres://shop:password@db/shop`) and the values of the row a database quotes in its error (`Key (email)=(…)`, `Duplicate entry '…'`, the lines of Postgres; also SQLite, SQL Server, Oracle, MongoDB, Redis and Prisma) become `[redacted]` in every text, plain logs included, and the rest of the sentence stays. In a breadcrumb it happens before the text is put in one line and cut. No option lets them through (`contract/driver_text.json`).
- The values written by hand in a statement that a library repeats in its error or in a log (`[SQL: … where email = '…']`, `insert into … values ('…') - …`) become `[redacted]` too, quoted or as a number, wherever the statement is in the text; the statement stays.
- A statement is also known with the words a database takes before the table (`update or ignore …`, `delete quick from …`, `replace delayed into …`, `delete from only …`), with a join before its `set`, and as a `merge`.
- The commands MongoDB's drivers log lose their values, in a text and in the fields `command` and `reply` beside `commandName` and `requestId`: the command, the collection and the names of the fields stay, and a document the driver cut goes whole (`contract/command_log.json`). What Elixir's own libraries write in terms goes whole: the parameters in the log of `mongodb_driver` (`CMD insert "people" [redacted] db=0.4ms`), the event its handler logs, and the query of Ecto's MongoDB adapter.
- The queries an ORM logs keep the query and lose its parameters and the values written in it: Ecto's `QUERY OK … ["ana", 7]`, also in one line, and those of another language's ORM that arrive in a text, in a field or in an object turned into text (`query_logs` and `items`, in `contract/driver_text.json`). The name of the logger says it too (`logger: "ecto"`). What Ecto, Postgrex, Exqlite and Ash write in their errors goes the same way: the struct, the `Params`, `record with id: 7 not found`, the statement a driver keeps.
- In a text, an error or a log of MySQL or MariaDB, what is between double quotes in a statement is a value, and becomes `[redacted]`; it is so too where the table is between backticks.
- A `Bearer …` or a JWT inside a statement goes whole: with a group of digits between dashes in it, only the digits were hidden, as a number of the statement, and the rest of the token went out. It is so in texts, exceptions, breadcrumbs and the query of a span. So does the value of a field or a parameter with a secret's name (`api_key: …`, `token = …`, `{token: …}`), and, outside a statement, a word of 16 characters or more with letters and digits after such a name and a space. The colour of a terminal around `Bearer` no longer hides the token from the redaction.
- More of what databases repeat in an error: MongoDB's `failingDocumentId` and `consideredValue`, MySQL's `value is out of range in '…'`, a JSON Postgres could not read, Go's `statement: Error 1062 …`, and what asyncpg and pgx say of an argument.
- A secret beside an unusual space (`\u00a0`, `\ufeff`, `\u2028`…) is hidden whole, in every text and in a query. In `token=abc\u0085def`, `def` used to go out: that character, like `\x1c`, no longer ends the value.
- `fita_sh_tracing`: the values in the query of a database span (`db.query.text`, `db.statement`) become `?`, whatever instrumentation made the span, numbers included (`WHERE id = 7 AND email = 'ana@…'` goes as `WHERE id = ? AND email = ?`). A MongoDB command keeps its fields, and a Redis command only its name and the start of the key (`GET session:?`); a command that isn't one of theirs becomes `?`, also in the span's name and operation. The names, the `$1` and the rest of the query stay, and Ecto's query is only cut after that.
- `capture_crashes: false` also stops the errors of the processes that crash, which still went out through the `Logger`; the crash stays as a log.
- `with_user(nil, fun)`, with nobody signed in, runs `fun` with no user, and `identify(nil)` sends nothing.
- A flag with a rule by cohort no longer counts the exposure before Fita says the user's cohorts.
- The errors inside a class of Ash go with it, and so do what `Plug.Conn.WrapperError` wraps and the error in a log's field.
- An error that left a `with_user`, a `with_fields` or a span carries what was around it, even when it is captured outside.
- `capture_error(nil)` arrives as `No error was given`.
- `Application.stop(:fita_sh)` no longer waits forever in an app that has `:telemetry`: a restart of the SDK's application goes through.
- `FitaSh.track/2` takes an atom as the event's name, as the flags and the metrics do. It was ignored, with no warning.
- The processor of `fita_sh_tracing` written twice in the app's list sends each span once.
- Two requests of the same trace in this node (a page that makes several at once) each keep their own root span: the user and the flags of one no longer go to the other's, and one that ends without an error no longer takes the other's error with it.

## [0.1.0] - 2026-12-20

### Added

- The first version: `fita_sh` (logs through `Logger`, errors, metrics, events and flags decided on the server) and `fita_sh_tracing` (traces through OpenTelemetry).
