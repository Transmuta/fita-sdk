# Changelog

All notable changes to this line of packages. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the versions follow the promise in [docs/versioning.md](../docs/versioning.md): a patch never changes what an app relies on; while in 0.x, a minor version may, and says so under **Breaking**.

## [Unreleased]

### Breaking

- `redact.allow` lets any exact name through, credentials included, with a warning. Before, a credential's name there was ignored: **check your `allow` list before updating**, because a `password` or `token` in it now goes out in the clear. `Bearer …` and a JWT never do.
- Redaction by field name (`contract/redact.json`, version 2) hides less: `True`, `False` and a count of tokens (`has_password=True`, `prompt_tokens=812`) now go out, and CPF, CNPJ, card and CVV count as a whole word of the name (`card_number` is hidden, `discard` is not). To keep hiding one, name it in `redact={"fields": ["prompt_tokens"]}`.
- The `traceparent` no longer goes in every outgoing call, only to the addresses in the new `trace_propagation_targets` (`FITA_TRACE_PROPAGATION_TARGETS`), and to none by default: the trace's id was going to every company the app calls. **To keep a trace whole across your services, name them** (`["api.example.com", "*.internal.example"]`), or `["*"]` for what it did before. An app with its own OpenTelemetry keeps its own propagation.
- Logs are capped in bursts, by default at 10,000 per 5 s, counting warnings and errors apart from the rest. What goes over is dropped, and one `fita.dropped` warn log says how many. `burst={"max": …, "period": …}` changes it and `burst=False` turns it off.
- Requests to a health probe or the metrics scrape, and a GET to a static file, no longer become traces or points of the request duration. `trace_routine=True` and `ignore_static_assets=False` keep them; `ignore_paths` adds paths.
- `flags_interval` goes from 1 s to 1 h.
- `fita.capture_error()` with nothing to capture sends "No error was given (None)", and no longer nothing.

### Added

- `fita.with_fields(**fields)`, and the last 50 steps of the request (breadcrumbs) on its errors: its logs and its outgoing requests, through `http.client` (`urllib`, `requests`, `urllib3`), `httpx` and `aiohttp`. `breadcrumbs=False` turns them off.
- `fita.span(name, attributes)`, `fita.heartbeat(slug)` and `fita.with_heartbeat(slug)`.
- `with_user`, `with_fields`, `span` and `with_heartbeat` also as `async with` and as decorators, on functions, coroutine functions and generators.
- `fita.aws_lambda.wrap_handler`, for AWS Lambda.
- `ignore_errors`, `keep_properties`, `ignore_paths`, `trace_routine`, `ignore_static_assets`, `trace_propagation_targets`, `burst` and `breadcrumbs` in `fita.init`.
- Properties and the device of the user, for the flag rules by property and by device: `fita.with_user(id, properties={"plan": "pro"})`, and in `identify`. The device comes from the request's `User-Agent`.
- `fita.get_browser_flags()` and `fita.to_html_json`, for the page's first paint, and `fita.get_all_flags()`.
- `fita.error("payment failed", err)`: an error in place of the fields goes as `error`, with its stack and cause.
- The code and names a driver puts on an error go as fields of it (`error.code`, `error.constraint`, `error.table`…): psycopg, psycopg2, asyncpg, MySQL's, `sqlite3`, SQLAlchemy, Django, botocore, and the system's.
- Warnings for a call before `fita.init`, for no release outside development, for each option value that will not do, and for uWSGI without `enable-threads`.

### Changed

- A thread and a `ThreadPoolExecutor` task carry the user, the fields and the span of whoever started them. A thread that a request starts and leaves running keeps that request's user.
- A Celery task and an RQ job continue the trace of the request that queued them, and each one has its own fields and breadcrumbs.
- A line written to `logging` or loguru alone as JSON becomes the log's message, level and fields (`contract/log-lines.json`).
- Framework errors carry the request's method and the route's template, and an event tracked in a request goes with the route as its page.
- The address of an outgoing request goes to its span with the path cleaned: a webhook, a token, an email or an id in it becomes `[redacted]`. `breadcrumbs={"full_paths": True}` keeps it whole.
- The exposure of a flag goes once per flag, user and variant, and a flag with a rule by cohort only counts after Fita says the user's cohorts.
- Flag rules in a shape this SDK does not know are not used: the last ones it understood stay, with one warning.
- Errors go several at a time (up to 20 requests): one at a time, a burst was lost when the process ended.
- A log costs about 40% less time in the app.

### Fixed

- The password in a connection address (`postgres://shop:password@db/shop`) and the values a database quotes in its error (`Key (email)=(…)`, `Duplicate entry '…'`, SQLAlchemy's `[SQL: …]` and `[parameters: …]`, the piece of the query) become `[redacted]` in every text, also in the `repr` of an error: plain logs, fields and their names, errors, breadcrumbs and spans. It covers Postgres, MySQL, SQLite, SQL Server, Oracle, MongoDB and Redis. No option lets them through (`contract/driver_text.json`).
- The values written by hand in a statement that a library repeats in its error (SQLAlchemy's `[SQL: …]`, and others) become `[redacted]`, wherever the statement is in the text: the ones between quotes or `$$`, and the numbers. The statement stays.
- A secret beside an unusual space (`U+FEFF` before the name, `U+0085` or `U+001C` inside the value: `token=abc`) went out whole or in part. It becomes `[redacted]`.
- Each log, event or flag woke the thread that sends, which took the interpreter from the app and read the whole queue only to go back to waiting. It now wakes when there is something to send, and a request costs less.
- The query of a database span (`db.query.text`, `db.statement`, and a name made from it) goes out without its values, whatever instrumentation made it: each one becomes `?`. It covers SQL, MongoDB and Elasticsearch documents, and Redis commands. A command that Redis or MongoDB doesn't have is what somebody sent, and becomes `?` in the operation and in the name of the span too. No option lets them through.
- The message of a database's error no longer takes the row's values with it (Postgres's `DETAIL`, the piece of the statement, SQLAlchemy's `[SQL: …]` and `[parameters: …]`), in the error, its causes, a log and the span.
- uWSGI with a master and without `lazy-apps`: the workers could stop answering, because the SDK's threads were running in the master when it forked. They now start in each worker.
- A `fork` in the middle of the SDK's first request (Gunicorn with `--preload`) could leave the child stopped at its first use of the network.
- The children of `multiprocessing` (`Pool`, `ProcessPoolExecutor`) send what they have before they leave.
- `with_user(None)`, with nobody signed in, runs with no user, and so does the text of nothing (`"None"`, `"null"`) or an object that is not an id: every visitor became one user called "None".
- An error caught outside the `with_user` it came from still carries the user.
- The errors inside an `ExceptionGroup` go with it.

## [0.1.1] - 2026-12-20

### Added

- The first version on PyPI (0.1.0 is not there): logs, errors, metrics, Analytics and Flags, with no dependencies, and traces with the `tracing` extra.
