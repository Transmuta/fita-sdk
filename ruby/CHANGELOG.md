# Changelog

All notable changes to this line of packages. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the versions follow the promise in [docs/versioning.md](../docs/versioning.md): a patch never changes what an app relies on; while in 0.x, a minor version may, and says so under **Breaking**.

## [0.2.0] - 2026-12-31

### Breaking

- Redaction by field name (`contract/redact.json`, version 2) hides less, and `redact: { allow: }` releases more:
  - `true`, `false` and a count of tokens (`has_password: true`, `prompt_tokens: 812`) now go out. To keep hiding one, name it in `redact: { fields: ["prompt_tokens"] }`.
  - CPF, CNPJ, card and CVV count as a whole word of the name: `card_number` is still hidden, and `discard` and `cardinality` go out.
  - `allow` lets any exact name through, credentials included, with a warning. Before, a credential's name there was ignored: **check your `allow` list before updating**, because a `password` or `token` in it now goes out in the clear. `Bearer …` and a JWT never do.
- `fita-sh-tracing`: with `Fita::Tracing.start`, the `traceparent` no longer goes in every outgoing call, only to the addresses in the new `trace_propagation_targets` (`FITA_TRACE_PROPAGATION_TARGETS`), and to none by default. **To keep a trace whole across your services, name them** (`["api.example.com", "*.internal.example"]`), or `["*"]` for what it did before. An app that sets up OpenTelemetry itself keeps its own propagator.
- Requests to a health probe or the metrics scrape (`contract/routine.json`), and a GET to a static file (`contract/static-assets.json`), no longer become traces or request metrics. `trace_routine: true` and `ignore_static_assets: false` keep them; `ignore_paths` adds paths (Rails' `/up`).
- Logs are capped in bursts, 10,000 per 5 s by default, counting warnings and errors apart from the rest. What goes over is dropped, and one `fita.dropped` warn log says how many. `burst: { max:, period: }` changes it and `burst: false` turns it off.
- A `Logger` line written alone as JSON becomes the log's message, level and fields (`contract/log-lines.json`).
- The user of `with_user` and of a request ends with it. A thread created inside that outlives it goes on with no user, unless the block returned the thread; before, a pool's thread born in a request put that user on everybody's work. Open a `with_user` in the thread's own work if it needs one.
- `flags_interval` goes from 1 s to 1 h. A negative or tiny one became the default or asked Fita without stopping.

### Added

- `Fita.with_fields(fields) { }`, and the request's last 50 steps on its errors (`contract/breadcrumbs.json`): its logs and its `Net::HTTP` calls, without the query and without what can be a secret in the path. `breadcrumbs: false` turns it off.
- `Fita.span(name, attributes) { }`, with `fita-sh-tracing`.
- `Fita.heartbeat(slug)` and `Fita.with_heartbeat(slug) { }`, for a heartbeat in Monitors that has the project-key option on.
- `Fita.get_all_flags`, `Fita.get_browser_flags` and `Fita.to_html_json`, for a page that starts with the right variants.
- `Fita::Lambda.wrap_handler`, for AWS Lambda.
- The options `ignore_errors`, `burst`, `breadcrumbs`, `keep_properties`, `ignore_paths`, `trace_routine`, `ignore_static_assets` and `trace_propagation_targets`.
- The traits of the user in `with_user` (`email`, `company`, `properties`, `device`) and `properties` in `identify`, for the flag rules by property, and flag rules by device, from the `User-Agent` of the request (`contract/devices.json`).
- The code and names a driver puts on an error go as its fields (`error.code`, `error.constraint`, `error.table`…), also from what caused it. Never Postgres's detail, the SQL or its values.
- An error in place of a log's fields (`Fita.error("payment failed", e)`) goes as `error`, with its stack and cause. Before, it was lost.
- An error a framework caught carries the request's method and the route's template, never the address.
- Warnings for a call before `Fita.init`, for no release outside development, and for each wrong value of an option.

### Changed

- A job (ActiveJob, Sidekiq) continues the trace of the request that queued it.
- The exposure of a flag goes once per flag, user **and variant**, and for a rule by cohort only after Fita says the user's cohorts.
- Errors go up to 20 at a time. One at a time, a burst was lost when the process ended (`contract/sending.json`).
- An event tracked in a request goes with its route as the page.
- The address of an outgoing call goes to its span with the path cleaned as in the steps.
- `capture_error` of an error already sent returns the id it went with; before, `nil`.
- Flag rules in a shape this SDK does not know are not used: the last ones stay, with one warning.

### Fixed

- The password in a connection address (`postgres://shop:password@db/shop`) and the values a database quotes in its error (`Key (email)=(…)`, `Duplicate entry '…'`, `Failing row contains (…)`, the piece of the query) become `[redacted]` in every text, also in the `inspect` of an error and in its `full_message`, with the colours of a terminal or not: plain logs, fields and their names, errors, breadcrumbs and spans. It covers Postgres, MySQL, SQLite, SQL Server, Oracle, MongoDB and Redis. No option lets them through (`contract/driver_text.json`).
- The values written by hand in a statement that a library repeats in its error (the `sqlite3` gem puts it after its message, and others do too) become `[redacted]`, wherever the statement is in the text: the ones between quotes or `$$`, and the numbers. The statement stays.
- The queries an ORM logs in debug lose their values and keep the query: Rails (Active Record) and Sequel, and the ones of other languages that arrive in a text. Recognized by their shape, or by the log's `logger`; `binds`, `params` and the like beside a query become `[redacted]`, and how long it took stays. A whole statement alone in a log loses the values written in it too.
- The commands MongoDB's own drivers log at debug had every value the app sent, and the whole reply. In the log of the `mongo` gem, which Mongoid uses too, the whole command becomes `[redacted]`, and its name and the database stay; in the ones of other languages, which are JSON, the names of the fields stay too, and each value becomes `?` (`contract/command_log.json`).
- The words MySQL, SQLite and Postgres take between the first word of a statement and the table (`UPDATE OR ABORT t`, `REPLACE LOW_PRIORITY INTO t`, `DELETE QUICK FROM t`, `DELETE FROM ONLY t`), an `UPDATE` with a `JOIN` and a `MERGE` hid the statement from the search, and its values went out. They are found now.
- In a text or an error of MySQL or MariaDB, what is between double quotes in a statement is a value, and goes. So it is when the table's name is between backticks, and in GORM's log.
- A JSON or an `inspect` with a query and its parameters, written in a text (`query {"sql":"select … = ?","bindings":["ana"]}`), loses the parameters and the values in the query. So does a log whose message is a query and whose fields are numbered, or a list in `context`.
- The statement SQLite writes in the line after its error, the value pgx could not encode, and Python's `'…' does not appear to be an IPv4 or IPv6 address` become `[redacted]`.
- A secret with no quotes inside a statement (`where a = Bearer …`, a JWT, `token = 8S-4932-…`, `{token: …}`) lost only the numbers in the middle of it, and the rest went out. It goes whole, in logs, breadcrumbs, errors and the query of a span.
- A `Bearer` token with the colour of a terminal before it, and a word of 16 characters or more with letters and digits after a secret's name and a space (`api_key: 8S-4932-…`), went out. They become `[redacted]`.
- `decode=1.5ms`, in Ecto's log, is a time and stays.
- More of what databases repeat goes too: MongoDB's `failingDocumentId` and `consideredValue`, MySQL's `value is out of range in '…'`, a JSON Postgres could not read, and the parameter asyncpg refused.
- The query of a database span (`db.query.text`, `db.statement`, and a name made from it) goes out without its values, whatever instrumentation made it: each one becomes `?`. It covers SQL, MongoDB and Elasticsearch documents, and Redis commands. A command that Redis or MongoDB doesn't have is what somebody sent, and becomes `?` in the operation and in the name of the span too. No option lets them through.
- A secret beside an unusual space (a no-break one around the `:`, `U+FEFF` before the name, `U+0085` inside the value: `token=abc`) went out whole or in part. It becomes `[redacted]`.
- Each log, event or flag woke the thread that sends, only for it to go back to waiting. It now wakes when there is something to send, and a request costs less.
- `with_user(nil) { }`, with nobody signed in, runs the block with no user, and `identify(nil)` sends nothing.
- `capture_error` with no error at all arrives as `No error was given`; before, nothing was sent.
- The errors inside one that gathers several (`Concurrent::MultipleErrors`) go with it.
- An error caught outside `with_user` or `with_fields` still carries the user and the fields of the block it left.
- The package loaded twice in a process keeps one client.
- A Postgres error goes without what the server adds to its message, the row's values (`DETAIL`) and a piece of the query, also through ActiveRecord and in an instrumentation's span.
- `fita-sh-tracing`: `Fita::Tracing.start` in an app that had already added Fita's processor sent each span twice. A Sinatra request's span carries its route.
- Puma no longer warns about the SDK's threads with `preload_app!`.

## [0.1.0] - 2026-12-20

### Added

- The first version: `fita-sh` (logs, errors, metrics, Analytics and Flags, with no dependencies) and `fita-sh-tracing` (traces).
