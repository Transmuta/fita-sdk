# Changelog

All notable changes to this line of packages. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the versions follow the promise in [docs/versioning.md](../docs/versioning.md): a patch never changes what an app relies on; while in 0.x, a minor version may, and says so under **Breaking**.

## [0.2.0] - 2026-12-31

### Breaking

- `fita-sh/fita` and `fita-sh/fita-tracing` go together: update both in the same `composer update`.
- What a database driver writes with a row's values no longer leaves the app: Postgres's `DETAIL`, MySQL's `Duplicate entry '…'`, and the values Laravel's `QueryException` puts in the SQL (it goes with `?`, after `Query:`). They went in the error's message, and also in a log or a field where the app writes that message (`$logger->error($e->getMessage())`): there, Laravel's query goes as `[redacted]`. The code, the constraint, the table and the column go as fields (`error.*`, `contract/error_details.json`). Errors grouped by the old message may open as new ones.
- Logs are capped in bursts, by default at 10,000 per 5 s in each process, counting warnings and errors apart from the rest. What goes over is dropped, and one `fita.dropped` warn log says how many. `'burst' => ['max' => …, 'period' => …]` changes it and `'burst' => false` turns it off.
- Requests to a health probe or the metrics scrape (`contract/routine.json`), and a GET to a static file (`contract/static-assets.json`), no longer become traces or request metrics. `trace_routine` (`FITA_TRACE_ROUTINE`) keeps the first ones, `ignore_static_assets` (`FITA_IGNORE_STATIC_ASSETS=false`) the second, and `ignore_paths` (`FITA_IGNORE_PATHS`) adds paths.
- A log line written alone as JSON, through Monolog, PSR-3 or PHP's own errors, becomes the log's message, level and fields (`contract/log-lines.json`).
- Redaction by field name (`contract/redact.json`, version 2) hides less, and `redact.allow` releases more:
  - `true`, `false` and a count of tokens (`hasPassword: true`, `prompt_tokens: 812`) now go out. To keep hiding one, name it in `'redact' => ['fields' => ['prompt_tokens']]`.
  - CPF, CNPJ, card and CVV count as a whole word of the name: `card_number` and `cardNumber` are still hidden, and `discard` and `cardinality` go out.
  - `allow` lets any exact name through, credentials included, with a warning. Before, a credential's name there was ignored: **check your `allow` list before updating**, because a `password` or `token` in it now goes out in the clear. `Bearer …` and a JWT never do.
- The refresh of the flag rules goes from 1 s to 1 h (`flags_interval`); a value outside it is set to the limit, with a warning.

### Added

- `Fita::withFields($fields, $fn)`, and a trail of the request's last 50 steps (breadcrumbs) on its errors: its logs and its calls through Laravel's `Http::` or the Guzzle middleware (`contract/breadcrumbs.json`). `'breadcrumbs' => false` turns it off.
- `Fita::span($name, $fn, $attributes)`, with `fita-sh/fita-tracing`.
- `Fita::heartbeat($slug)` and `Fita::withHeartbeat($slug, $fn)`, for a heartbeat in Monitors that accepts the Sentry check-in.
- `Fita::getBrowserFlags()` and `Fita::toHtmlJson()`, so a page rendered on the server shows the right variant at once; `Fita::getAllFlags()`, for the server's own use.
- Properties of the user, for the flag rules by property: `Fita::identify($id, ['properties' => ['plan' => 'pro']])` and `Fita::withUser($id, $fn, ['properties' => …])`. Those named in `keep_properties` also go to Fita (`contract/person.json`).
- Flag rules by device: it comes from the request's `User-Agent` (`contract/devices.json`).
- `Fita::error('payment failed', $err)`: an error in place of the fields.
- `ignore_errors` (`contract/ignore_errors.json`).
- `trace_propagation_targets` in `Fita::init`, `FITA_TRACE_PROPAGATION_TARGETS` everywhere and not only on Laravel, and `*` for all.
- The errors inside a Messenger `HandlerFailedException` go with it.
- Laravel: a task of the scheduler is a span, and its error is sent from inside it. Symfony: a Messenger message continues the trace of whoever sent it.
- Laravel's `config/fita.php` and Symfony's `fita.yaml` take the new options. A published `config/fita.php` keeps working: each option missing from it has its default.
- Warnings: a call before `Fita::init`, no release outside development, and each option with a wrong value.

### Changed

- An error a framework caught goes with the request's method and the route's template (`/orders/{id}`), never the address, and an event tracked in a request, with that template as its page.
- Errors go several at a time (up to 20 requests), so a burst arrives before the process ends (`contract/sending.json`). After a failure, a single request tries again.
- The address of an outgoing call goes to its span with the path cleaned as in the breadcrumbs. `'breadcrumbs' => ['full_paths' => true]` keeps it whole.
- The exposure of a flag goes once per flag, user **and variant**.
- Flag rules in a shape this SDK doesn't know are not used: the last ones it understood stay (`contract/flag_rules.json`).
- Symfony: the request's span has the route in its name (`GET /orders/{id}`).

### Fixed

- The password in a connection address (`postgres://shop:password@db/shop`, also one with spaces that the address could not take) and the values a database quotes in its error (`Key (email)=(…)`, `Duplicate entry '…'`, `invalid input syntax for type integer: "…"`, the piece of the query in `at or near "…"`; Postgres, MySQL, SQLite, SQL Server, Oracle and MongoDB) become `[redacted]` in every text: plain logs, fields and their names, errors, steps and spans, whoever wrote them, also in a query of Laravel's with the value written in it by hand, and where the text was escaped (`\n`, `\"`). In a step, before it is cut. No option lets them through (`contract/driver_text.json`).
- The values written by hand in a statement that a library repeats in its error become `[redacted]` too: texts, numbers and dollar quotes, wherever the statement is in the text, the stack included. The statement stays. Laravel's `QueryException` now arrives as `(Connection: pgsql, Query: insert … values (?))`, with `Query` in the place of `SQL`; where the app wrote that message itself, it still goes as `SQL: [redacted]`.
- More sentences that quote a value become `[redacted]`: MySQL's and Postgres's about a variable, an XPath, a time zone or a text search, SQLite's about a column or a JSON path, MongoDB's about a conversion or an operator, Redis's about a command it doesn't know, and the object Prisma shows in a call it refuses.
- The query of a span (`db.query.text`, `db.statement`, and the span's name when it is the query) goes without the values written in it, whatever instrumentation made it: `where email = 'ana@example.com' and age > 30` goes as `where email = ? and age > ?`. SQL, MongoDB's and Elasticsearch's documents, and Redis commands: a MongoDB command keeps its collection and its fields, and a Redis one only its name and the start of the key (`GET session:?`). A command that Redis or MongoDB doesn't have becomes `?` in the query, in the span's name and in `db.operation.name`. On Laravel, before the text is cut.
- Laravel's `route:cache` and queued closures: the file name of a closure is its whole source, with what is typed in it, and it no longer goes out in the stack, in the function's name or in a message (`called in … on line 7`). It goes as `laravel-serializable-closure`, with the line. Errors grouped by the old name may open as new ones.
- The queries an ORM logs lose their values and keep the query: Laravel's query log (a `DB::listen` that writes the query and its bindings in the message or in fields, `DB::getQueryLog()` in a field, or through `json_encode`, `var_export` or `print_r`), Doctrine's logging middleware, and the ones of other languages that arrive in a text. Recognized by their shape, by the field (`sql`, `query`) or by the log's `logger`; `bindings`, `params`, `args` and the like beside a query become `[redacted]`, and how long it took stays. A whole statement alone in a log loses the values written in it too.
- The commands MongoDB's drivers log at debug lose their values, in a text and in the fields `command` and `reply`: the command, the collection and the names of the fields stay, and a document the driver cut goes whole (`contract/command_log.json`).
- In a text or an error of MySQL or MariaDB, what is between double quotes in a statement is a value, and goes.
- More of what databases repeat goes too: MongoDB's `failingDocumentId` and `consideredValue`, MySQL's `value is out of range in '…'`, and the statement in the line after SQLite's error.
- A secret with numbers in it, inside a statement or beside one, is hidden whole: `where a = Bearer 8S-4932-…`, a JWT, `api_key: 8S-4932-…`, a password in an address. Before, only its numbers went, and the rest went out. A long word with letters and digits under a secret name after a space (`api_key: 8f3a9c1d2e4b5a6f7081`) is hidden in any text, and so is a `Bearer` token after the colour of a terminal.
- A parameter with a secret name right after a Unicode space (`token=…` after a no-break space) is hidden in a text too. In a step too, which keeps Unicode's spaces as they are: as plain ones, they would end the value and the rest would go out. An address ends at them too: `http://shop:\u00a0password=@…` hid the wrong piece.
- A worker (Octane, queues, Messenger) starts each request and job with nothing of the previous one, and a job on the `sync` queue gives the request back what was its own.
- A flag with a rule by cohort no longer counts the exposure before Fita says the user's cohorts.
- `Fita::withUser(null, $fn)` and an empty id run with no user, and `identify` of nobody sends nothing.
- `Fita::captureError(null)` arrives as `No error was given (null)`.
- With Fita silent, a call in a worker waits at most 2 s, for one answer, and not 2 s for each kind of data; and the end of a request too.
- On PHP-FPM without APCu, two requests ending together could erase each other's mark of an exposure, which then went twice.
- An app with Fita's `SpanProcessor` twice in its `TracerProvider` sends each span once.

## [0.1.0] - 2026-12-20

### Added

- The first version: `fita-sh/fita` (logs, errors, metrics, Analytics and Flags, with no dependencies) and `fita-sh/fita-tracing` (traces).
