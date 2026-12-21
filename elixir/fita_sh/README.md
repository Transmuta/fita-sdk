# fita_sh

The [Fita](https://fita.sh) SDK for Elixir: logs, errors, metrics, Analytics and Flags, in a package with no dependencies (only the Elixir and Erlang standard library). It requires Elixir 1.18 or newer, with OTP 26 or newer.

```elixir
# mix.exs
{:fita_sh, "~> 0.1"}
```

```elixir
# config/runtime.exs (the secret key comes from FITA_KEY)
config :fita_sh, service: "checkout", env: config_env()
```

The `:fita_sh` application starts on its own from the configuration, and the environment variables (`FITA_KEY`, `FITA_REGION`, `FITA_HOST`, `FITA_SERVICE`, `FITA_ENV`, `FITA_RELEASE`, `FITA_LOG_LEVEL`, `FITA_SAMPLE_RATE`, `FITA_METRICS`, `FITA_IGNORE_PATHS`, `FITA_TRACE_ROUTINE`, `FITA_ENABLED`) win over it. In a script, `FitaSh.init(service: "importer")` does the same. Without `service`, `OTEL_SERVICE_NAME` is used, then the name of the release or of the Mix app. The batch can be tuned with `batch: [interval: 1000, max_items: 500, max_bytes: 1_048_576]` (the default is also the limit), and the region comes from the key.

```elixir
def checkout(conn, %{"order" => order}) do
  FitaSh.with_user(conn.assigns.user.id, fn ->
    if FitaSh.flag("free-shipping", false), do: apply_free_shipping(order)

    try do
      charge(order)
      FitaSh.info("charged", %{order: order})
      send_resp(conn, 200, "")
    rescue
      e ->
        FitaSh.capture_error(e, %{order: order}, stacktrace: __STACKTRACE__)
        send_resp(conn, 502, "")
    end
  end)
end
```

- **Logs:** `FitaSh.debug/info/warn/error(message, fields)`, and whatever the app writes with the `Logger`, with its metadata. A text the app logs alone as JSON, with a `message` or `msg` (`Logger.info(JSON.encode!(%{message: "order paid", severity: "warning", order: 88231}))`), becomes that message, with its level (`level` or `severity`) and the rest as fields you can filter on.
- **Errors:** `FitaSh.capture_error(error, fields, stacktrace: __STACKTRACE__)`. The cause goes in the `:cause` field of the exception (`defexception [:message, :cause]`). A process that crashes is sent on its own, through the crash report, and so is an exception in Phoenix and LiveView; in a script, so is the error that escapes, and the script exits with the same code. An Oban job that fails becomes an error on every attempt, as in Sentry, with the worker, the queue, the attempt and the state (`oban.state` is `discard` on the last one); the job's arguments are not sent. The same error goes out only once, whichever way it comes: a `capture_error` before a `reraise` does not repeat the error of the crash.
- **Flags:** `FitaSh.flag(name, fallback)` and `FitaSh.variant(name, fallback)` answer right away, from the rules in memory. To wait for the rules at startup, `FitaSh.ready()`.
- **Analytics:** `FitaSh.track(event, properties)` and `FitaSh.identify(id, %{email: ..., company: ...})`.
- **Metrics:** `FitaSh.metric(name, value, labels, type: ..., unit: ...)`, and, on their own, those of the app and of the requests (below).
- **The user:** inside `FitaSh.with_user(id, fn -> ... end)`, the logs, errors, events and flags carry that user. The tasks the block waits for (`Task.async`, `Task.async_stream`, `Task.Supervisor.async` and the like) inherit the user; a detached task (`Task.start`, `Task.Supervisor.start_child`) does not, because it can outlive the request: use `FitaSh.with_user` inside it.
- **Phoenix's logged-in user:** with `plug FitaSh.Plug` in the pipeline, after whatever puts the user in the connection (`fetch_current_scope_for_user` from `phx.gen.auth`), `current_scope.user.id` (or `current_user.id`) becomes the user of the request, the id only. In LiveView, it comes from the socket on its own. The code's `with_user` wins over it, and `config :fita_sh, capture_user: false` turns it off.
- **Traces:** with `fita_sh_tracing`, each request becomes a trace, with its logs, errors and flags. The fraction of traces is `sample_rate` (1 by default); a request with an error goes whole even when it isn't sampled.
- **The end:** on `System.stop/1` and on `SIGTERM`, the SDK waits up to 2 s for the rest to be sent. In a script, `FitaSh.flush()` or `FitaSh.close()` at the end makes sure everything is sent.

No function raises: with the SDK off or Fita down, the app carries on as usual, and the flags answer with the latest rules that arrived (after `FitaSh.close()` too), or with the `fallback` when there are none. The SDK's warnings go out through the `Logger`, once a minute per topic.

Passwords, tokens, keys, `authorization` and cookies never leave the app: they become `[redacted]` before sending, with no option to let them through, in fields and in text (a `Bearer …`, a JWT, the `?token=…` of a URL, the field of an object written with `inspect` or as JSON), and also in the text the `Logger` builds from a map (`Logger.info(%{senha: ...})`, the last message and the state of a GenServer that crashed). Function arguments are not sent in the stacktrace or in the error message, and a Plug connection in a field goes with only the method, the path and the status. The field name goes through the same redaction. The email stays: to keep it from being sent, add the field (`redact: [fields: ["email"]]`) or use `before_send`. CPF, CNPJ and card numbers also become `[redacted]` by default, and you can adjust that with `redact: [allow: ["cpf"], patterns: false]`. The key doesn't get out either: it doesn't show up in the crash report of any SDK process, and a `:logger` filter, which only looks at the reports of the processes the key goes through (those of the SDK, of Erlang's HTTP client and of its TLS), replaces it with `[redacted]`. The full documentation is at https://fita.sh/docs/sdk.

## The release

Fita tells which deploy an error started in by the release: `FITA_RELEASE`, the `release:` option, or the commit the deploy platform reports (Render, Railway, Heroku, Fly, GitHub Actions, GitLab CI). With none, the SDK warns once through the `Logger` and sends no version: the version of the Mix release (`RELEASE_VSN`, the project's `0.1.0`) is not used, because it looks real and never changes from one deploy to the next.

Kubernetes reports no commit. Put it in the image at build time (`ARG GIT_SHA` and `ENV FITA_RELEASE=$GIT_SHA` in the Dockerfile, with `docker build --build-arg GIT_SHA=$(git rev-parse --short HEAD)`), or in the pod's env from a label the deploy sets:

```yaml
spec:
  template:
    metadata:
      labels:
        app.kubernetes.io/version: "9f3c2ab" # the commit, set by the deploy (kustomize, helm, sed)
    spec:
      containers:
        - name: api
          env:
            - name: FITA_RELEASE
              valueFrom:
                fieldRef:
                  fieldPath: metadata.labels['app.kubernetes.io/version']
```

## Metrics

```elixir
FitaSh.metric("queue.emails", length(queue))                             # the last value of the minute
FitaSh.metric("orders", 1, %{gateway: "pix"}, type: :counter)            # the sum of the calls
FitaSh.metric("charge.duration", 0.84, %{}, type: :histogram, unit: "s") # for the p95
```

The SDK adds up in memory and sends one point per combination of labels every minute: calling it on every request is cheap (around 1 µs, even with every core adding to the same metric). The caller adds straight into the SDK's ETS tables: there is no process in the middle to become a queue, and a process that crashes doesn't take the sum with it. Whatever changes on each call (the order id, the email) can't be a label: beyond 500 combinations per metric, the new ones add up in a single row, and the SDK warns through the `Logger`.

On their own, with OpenTelemetry's names:

- **the requests:** `http.server.request.duration`, in seconds, by method, route and status, with no need for the traces, through the `:telemetry` events that Bandit and Phoenix already emit: there is nothing to put in the router. The route is the template (`/orders/:id`), from Phoenix or from `Plug.Router`, and the URL is never sent. With Cowboy, Phoenix's endpoint does the measuring, until the response starts to go out; an app with only Plug and Cowboy isn't measured, nor is LiveView's websocket. A caller that gives up waiting counts without the status when Bandit notices the dropped connection, which doesn't always happen;
- **the app:** `process.cpu.utilization`, `process.memory.usage`, `beam.process.count`, `beam.memory.used` (by `beam.memory.type`: `processes`, `binary`, `ets`, `atom`, `code` and `other`) and `beam.run_queue.length`. Outside Linux, the memory is the BEAM's, and the CPU, only that of user code, without the system's. In a function (Lambda, Cloud Run), none of them is sent.

**The metrics the app already declares** with `Telemetry.Metrics` (the `MyAppWeb.Telemetry.metrics/0` of every Phoenix app: the queue, the pool, its own numbers) go to Fita with `FitaSh.TelemetryMetrics` in the supervision tree, next to the `:telemetry_poller` that measures them, with no collector in between:

```elixir
children = [
  {:telemetry_poller, measurements: periodic_measurements(), period: 10_000},
  {FitaSh.TelemetryMetrics, metrics: metrics()}
]
```

`counter` and `sum` become counters, `last_value` a gauge, `summary` and `distribution` a histogram; the tags are the labels (after `keep`, `drop` and `tag_values`), the time goes in seconds and the bytes as `By`. They count as the app's metrics: they go with `metrics: :all` or `:app`.

**The health probe and the metrics scrape** (`/health`, `/healthz`, `/ready`, `/readyz`, `/live`, `/livez`, `/metrics` and the paths under them) don't count in the request duration, nor become traces: Kubernetes calls them every few seconds in every pod. `ignore_paths: ["/saude"]` (or `FITA_IGNORE_PATHS=/saude,/ping`) adds yours, and `trace_routine: true` (or `FITA_TRACE_ROUTINE=true`) keeps them all.

Metrics count toward the plan's GB, 30 bytes per point (a histogram, one point per bucket): the app's come to about 13 MB a month per node, and each route in use, up to 20 MB. `metrics: :app` (or `FITA_METRICS=app`) keeps only those from `FitaSh.metric`, and `:off` turns them all off. In a function, `FitaSh.flush()` sends those from `metric` and those of the requests.
