# fita-sh

The Python SDK for [Fita](https://fita.sh), an observability platform that keeps logs, errors, traces, metrics, product analytics and feature flags in one place. No dependencies, Python 3.10 or later.

## Install

```sh
pip install 'fita-sh~=0.1.1'           # or 'fita-sh[tracing]~=0.1.1', with traces
```

## Quick start

Set `FITA_KEY` to the secret key of your Fita project, and turn the SDK on when the app starts:

```python
import fita

fita.init(service="checkout")  # the secret key comes from FITA_KEY

def charge_order(order, user):
    with fita.with_user(user.id):
        if fita.flag("free-shipping", False):
            apply_free_shipping(order)
        try:
            charge(order)
            fita.info("charged", order=order.id)
        except GatewayError as err:
            fita.capture_error(err, order=order.id)
            raise
```

From then on, unhandled errors, what the app writes with `logging` and the process metrics also go to Fita by themselves.

Or without touching the code: `fita-run python app.py` (or `fita-run gunicorn app:app`, `fita-run celery -A tasks worker`) turns on the SDK, and traces if the app has OpenTelemetry, all from the environment (`FITA_KEY`, `FITA_SERVICE`, `FITA_ENV`...).

The SDK never takes the app down: if Fita is unreachable, the app carries on, and flags answer with the last rules they got or with your fallback.

## What it does

- **Logs:** `fita.debug/info/warn/error(message, fields)`, or with an error in place of the fields (`fita.error("payment failed", err)`), which goes with its stack and its cause, plus what the app already writes through `logging` (the level the app configured applies). A line written alone as JSON, with a `message` or `msg`, becomes that message, with its level (`level` or `severity`) and the rest as fields. With structlog, add `fita.structlog.processor` to the chain, before the renderer; with loguru, `logger.add(fita.loguru.sink)`.
- **Errors:** `fita.capture_error(err)`. Unhandled errors are sent automatically (from the process, from threads and from `asyncio` tasks), and the process ends as it would without the SDK. Each error is sent only once, wherever it comes from, with the errors that caused it and the ones inside an `ExceptionGroup`. The code and the names a database driver puts on it go as fields (`error.code: 23505`, `error.constraint`, `error.table`), and what the driver adds to the message with the row's values (Postgres's `DETAIL`, SQLAlchemy's `[SQL: …]` and `[parameters: …]`) does not.
- **Frameworks:** a 500 in Django or Flask and a failed Celery task are sent automatically, from `fita.init` on, with the route's template (`/orders/<int:id>`) and never the address. In Django, `"fita.django.FitaMiddleware"` at the top of `MIDDLEWARE` gives each request its flags, the logged-in user and the trace; in Flask, that is automatic too. In FastAPI and Starlette, `app.add_middleware(fita.fastapi.FitaMiddleware)`. In RQ, `rq worker -w fita.rq.Worker`. The logged-in user (`request.user`, `flask_login`) becomes `with_user` automatically, only the id and only when the app has already loaded it; `fita.init(capture_user=False)` turns this off.
- **The user:** `with fita.with_user(user.id):` puts the user on every log, error, event and flag inside. With nobody signed in (`None`), it changes nothing.
- **The request's context:** `with fita.with_fields(tenant="acme"):` puts fields on every log and error inside; nested ones add up, and the inner one wins. The last 50 steps of the request (its logs, and its outgoing requests through `urllib`, `requests`, `urllib3`, `httpx` and `aiohttp`, with the method, the URL and the status) go with its error as breadcrumbs. The URL goes without the query, and its path without what can be a secret (a webhook, a token, an email, an id). They are kept per request, never for the whole process.
- **Flags:** `fita.flag(name, fallback)` and `fita.variant(name, fallback)` answer right away, with the rules in memory. To wait for the rules at startup, `fita.ready(5)`. The rules by property take `with_user(id, properties={"plan": "pro"})` (or `properties` in `identify`), which goes nowhere else unless you name it in `keep_properties`; the ones by device read the request's `User-Agent`. `fita.get_browser_flags()` gives the flags Fita marks for the browser, for `@fita-sh/browser`'s `bootstrap`, and `fita.to_html_json` writes them so that no value can close the `<script>`: `<script>window.FITA_FLAGS = {{ flags }}</script>`, with the text marked as safe in the template. `fita.get_all_flags()` gives every flag, for the server's own use.
- **Analytics:** `fita.track(event, properties)` and `fita.identify(id, email=..., company=..., properties=...)`.
- **Metrics:** `fita.metric(name, value, labels)`, plus the request and process metrics, which are automatic (see below).
- **Spans of your own:** `with fita.span("charge card", order=81):` times a block inside the request's trace; without traces, the code just runs.
- **Heartbeats:** `fita.heartbeat("backup-nightly")` says a job ran (`"error"` as the second argument, that it failed), and `with fita.with_heartbeat("backup-nightly"):` runs it and says how it went, with the duration. The heartbeat with that slug in Monitors has to accept the Sentry check-in (an option in it, off by default).
- **AWS Lambda:** `@wrap_handler` on the handler, from `fita.aws_lambda`: each invocation is a request of its own, and what it sent leaves before it answers (up to 2 s).
- **Serverless and scripts:** `fita.flush()` at the end of the function, or `fita.close()` at the end of the script. Timeouts are in seconds.

`with_user`, `with_fields`, `span` and `with_heartbeat` work with `with`, with `async with` and as decorators, on a function, a coroutine function or a generator. What is around the code follows it into `asyncio` tasks, new threads and `ThreadPoolExecutor`: a thread that a request starts and leaves running keeps that request's user.

## Traces

With the `tracing` extra, `fita.tracing.start()` turns on OpenTelemetry, and each request becomes a trace, with its logs, errors and flags (through the integrations above, or through `fita.tracing.wsgi(app)` and `fita.tracing.asgi(app)`). Calls made with `urllib` also become spans, and the OpenTelemetry instrumentations installed in the app (`requests`, `httpx`, `urllib3`, psycopg, SQLAlchemy, Redis...) turn on by themselves; `OTEL_PYTHON_DISABLED_INSTRUMENTATIONS` turns one off by name.

The `traceparent` goes only to the addresses in `trace_propagation_targets` (`["api.example.com", "*.internal.example"]`, or `["*"]` for all), so your other services continue the trace. **None by default**: the trace's id does not go to other companies. A Celery task and an RQ job continue the trace of the request that queued them, always.

With `sample_rate` (in `fita.init` or in `FITA_SAMPLE_RATE`, which wins over everything), only a fraction of the traces is sent, but a request with an error is always sent whole: the spans of an unsampled trace stay in memory until it ends, and are sent if any of them had an error. An error is the error status, `error.type`, the `exception` event or a 5xx from the server. There are limits (1,000 spans per trace, 1,000 traces waiting, 50,000 spans held in total, 60 s of waiting): past any of them, a trace without an error is left out and the SDK warns once. Sampling is by `trace_id`, with the same cut in every language; the `sampled` flag of an incoming `traceparent` does not decide (browsers mark all of them).

OpenTelemetry belongs to the app, within a version range (`>=1.46.1,<2`): you update it in your normal flow, without waiting for a release of ours. If the app already has its own OpenTelemetry set up, `fita.tracing.start()` adds Fita to it as one more destination, instead of starting a second one.

## Metrics

```python
fita.metric("queue.emails", len(queue))                                    # the last value of the minute
fita.metric("orders", 1, {"gateway": "pix"}, type="counter")               # the sum of the calls
fita.metric("charge.duration", 0.84, type="histogram", unit="s")           # for the p95
```

The SDK adds up in the process and sends one point per combination of labels every minute: calling it on every request costs about 3 µs, and no extra network request. Something that changes every time (the order id, the email) cannot be a label: past 500 combinations per metric, the new ones add up in a single series, and the SDK warns on stderr.

Sent automatically, with OpenTelemetry's names:

- **requests:** `http.server.request.duration`, in seconds, by method, route and status, with no need for traces. The route is the template (`/orders/<int:id>`), and the URL is never sent. Automatic in Flask; through `FitaMiddleware` in Django, FastAPI and Starlette; in a WSGI or ASGI app without a framework, through `fita.tracing.wsgi(app)` or `fita.tracing.asgi(app)`, which work even without the extra (in that case, without the route). In an app mounted in another (`app.mount`), the route comes without the prefix it was mounted on;
- **the process:** `process.cpu.utilization`, `process.memory.usage`, `process.thread.count` and `cpython.gc.collections`. Memory only on Linux: on other systems, the standard library only reports the peak. In a serverless function (Lambda, Vercel), none of them.

With several processes (Gunicorn, uvicorn, uWSGI), each one adds up its own, even with `--preload`: what the parent added up before forking is sent by the parent. A gauge becomes the average across them. uWSGI needs `enable-threads`: without it, no Python thread runs, and nothing is sent. `flush` sends the app's metrics and the request ones; the process ones go out only every minute and at the end.

Metrics count towards the GB of your plan, 30 bytes per point (a histogram, one point per bucket): the process ones add up to about 8 MB a month per process, and each route in use, up to 20 MB. `fita.init(metrics="app")` (or `FITA_METRICS=app`) keeps only the ones from `fita.metric`, and `off` turns them all off.

## Options

Everything goes in `fita.init`, and the environment variables (`FITA_KEY`, `FITA_SERVICE`, `FITA_ENV`, `FITA_RELEASE`, `FITA_LOG_LEVEL`, `FITA_SAMPLE_RATE`, `FITA_TRACE_PROPAGATION_TARGETS`, `FITA_METRICS`, `FITA_IGNORE_PATHS`, `FITA_TRACE_ROUTINE`, `FITA_IGNORE_STATIC_ASSETS`, `FITA_REGION`, `FITA_HOST`, `FITA_ENABLED`) win over the code. A value that will not do is said on stderr, and the default applies.

- `release`: the deploy's version, so Fita can tell which deploy an error started in. Without it, the commit the platform reports (Vercel, Render, Railway, Heroku, GitHub Actions, GitLab CI); with none, the SDK warns once. Kubernetes reports none: put it in the image (`ENV FITA_RELEASE=$GIT_SHA`) or in the pod's env.
- `service`: without it, `OTEL_SERVICE_NAME` or the project name in `pyproject.toml`.
- `env`: `production` by default. In `development`, it writes to stderr what it would send, and sends nothing.
- `log_level`: `info` in production, `debug` elsewhere.
- `burst`: at most 10,000 logs per 5 s by default, so a loop that logs without stopping does not spend the plan's GB. Warnings and errors count apart. A warn log (`fita.dropped`) says how many were dropped. `{"max": …, "period": …}` changes it; `False` turns it off.
- `ignore_errors`: errors never sent: a text that appears in the message or in `Type: message`, a regular expression, or an exception class.
- `breadcrumbs`: `False` turns them off; `{"full_paths": True}` keeps the whole path of each URL in them and in the outgoing spans.
- `ignore_paths`: more paths whose requests become neither a trace nor a point of the request duration. The probes and the metrics scrape (`/health`, `/healthz`, `/ready`, `/readyz`, `/livez`, `/metrics`) are always left out, unless `trace_routine=True`; so are static files, unless `ignore_static_assets=False`.
- `keep_properties`: the names of the user's properties that `identify` sends for Fita to keep.
- `flags_interval`: how often to fetch the flag rules, 30 s by default, from 1 s to 1 h.
- `batch`: `{"interval": 1.0, "max_items": 500, "max_bytes": 1048576}`. The maximums can only be lowered; the interval goes from 0.1 to 60 s.
- `redact`, `before_send`, `metrics`, `sample_rate`, `region` (`br`, `us`, `de`; the key's applies), `host` and `enabled`.

## What is hidden before it leaves the app

Passwords, tokens, keys, `authorization` and cookies become `[redacted]` before anything is sent, by field name, in English and Portuguese (`password`, `senha`), and also in the middle of a text: a `Bearer …`, a JWT, `?token=…`, a message built from a template (`"login %(password)s"`) and an object turned into text (`f"login {body}"`, a `json.dumps`, a `repr`).

What cannot be a secret stays: `has_password=True`, and a count of tokens (`prompt_tokens=812`). To let another field through, name it exactly: `redact={"allow": ["token_count"]}`. Its value then goes to Fita in the clear, and the SDK warns once when the name is a credential's. `Bearer …` and a JWT are hidden even then. To hide more, `redact={"fields": ["nickname"]}`.

What a database driver or an ORM writes in a text loses its values too, and no option lets them through: the password of a connection address, the row a database quotes in its error, and the query an ORM logs in debug (SQLAlchemy, Django, peewee, Tortoise), or the command PyMongo does, which keep their shape. Some values can't be told from the rest, and are sent: one written with no quotes in a query (`where name = ana`), the ones of a `select` with no table after a bracket (`[db] select 'ana'`), one between double quotes when nothing says that the database is MySQL and the table's name is not between backticks, the names of the fields of a MongoDB document, and what your own code writes in an error or a log. The same goes for some secrets in the middle of a text: a provider's key with no name beside it (`sk_live_…`), what comes after `Basic`, one after its name and a space when it has fewer than 16 characters or only letters or only digits (`token: abc123`), `(code=…`, a token the text cut in half, and the password of an address with an `@` and then a `/` in it that were not encoded, or that starts with a number and a `/`. In the query of a span, a name you add in `redact` hides its field, but a secret written there with no quotes may lose only its numbers.

Card numbers and Brazilian documents (CPF and CNPJ) also become `[redacted]` by default, by field name and by format; `"patterns": False` turns off the search by format.

The full documentation is at https://fita.sh/docs/sdk.
