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

- **Logs:** `fita.debug/info/warn/error(message, fields)`, plus what the app already writes through `logging` (the level the app configured applies). With structlog, add `fita.structlog.processor` to the chain, before the renderer; with loguru, `logger.add(fita.loguru.sink)`.
- **Errors:** `fita.capture_error(err)`. Unhandled errors are sent automatically (from the process, from threads and from `asyncio` tasks), and the process ends as it would without the SDK. The same error is sent only once, wherever it comes from.
- **Frameworks:** a 500 in Django or Flask and a failed Celery task are sent automatically, from `fita.init` on. In Django, `"fita.django.FitaMiddleware"` at the top of `MIDDLEWARE` gives each request its flags, the logged-in user and the trace; in Flask, that is automatic too. In FastAPI and Starlette, `app.add_middleware(fita.fastapi.FitaMiddleware)`. In RQ, `rq worker -w fita.rq.Worker`. The logged-in user (`request.user`, `flask_login`) becomes `with_user` automatically, only the id and only when the app has already loaded it; `fita.init(capture_user=False)` turns this off.
- **Flags:** `fita.flag(name, fallback)` and `fita.variant(name, fallback)` answer right away, with the rules in memory. To wait for the rules at startup, `fita.ready(5)`.
- **Analytics:** `fita.track(event, properties)` and `fita.identify(id, email=..., company=...)`.
- **Metrics:** `fita.metric(name, value, labels)`, plus the request and process metrics, which are automatic (see below).
- **Serverless and scripts:** `fita.flush()` at the end of the function, or `fita.close()` at the end of the script. Timeouts are in seconds.

## Traces

With the `tracing` extra, `fita.tracing.start()` turns on OpenTelemetry, and each request becomes a trace, with its logs, errors and flags (through the integrations above, or through `fita.tracing.wsgi(app)` and `fita.tracing.asgi(app)`). Calls made with `urllib` also become spans, and the OpenTelemetry instrumentations installed in the app (`requests`, `httpx`, `urllib3`, psycopg, SQLAlchemy, Redis...) turn on by themselves; `OTEL_PYTHON_DISABLED_INSTRUMENTATIONS` turns one off by name.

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

With several processes (Gunicorn, uvicorn), each one adds up its own, even with `--preload`: what the parent added up before forking is sent by the parent. A gauge becomes the average across them. `flush` sends the app's metrics and the request ones; the process ones go out only every minute and at the end.

Metrics count towards the GB of your plan, 30 bytes per point (a histogram, one point per bucket): the process ones add up to about 8 MB a month per process, and each route in use, up to 20 MB. `fita.init(metrics="app")` (or `FITA_METRICS=app`) keeps only the ones from `fita.metric`, and `off` turns them all off.

## Options

Besides `key`, `service`, `env` and `release`, `fita.init` accepts `region` (`br`, `us`, `de`; the key's region applies), `host`, `log_level`, `sample_rate`, `batch={"interval": 1.0, "max_items": 500, "max_bytes": 1048576}` (the default is also the limit), `redact`, `before_send`, `metrics` and `enabled`. Without `service`, the SDK uses `OTEL_SERVICE_NAME` or the project name in `pyproject.toml`. Environment variables win over the code.

## What never leaves the app

Passwords, tokens, keys, `authorization` and cookies never leave the app: they become `[redacted]` before sending, with no option to release them. Field names are recognized in English and Portuguese (`password`, `senha`). It also works inside a message built from a template (`"login %(password)s"`, `"login {password}"`). The same goes for an object turned into text (`f"login {body}"`, a `json.dumps`, a `repr`): the value of the field disappears, and the rest of the message stays. So does a `Bearer …` or a JWT in the middle of a text, and field names go through the same redaction as values.

Card numbers and Brazilian documents (CPF and CNPJ) also become `[redacted]` by default, and you can adjust that with `redact={"allow": [...], "patterns": False}`.

The full documentation is at https://fita.sh/docs/sdk.
