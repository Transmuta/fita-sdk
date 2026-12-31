# fita.sh/go

The [Fita](https://fita.sh) SDK for Go: logs, errors, metrics, Analytics and Flags, in a module with no dependencies (only the standard library). It requires Go 1.26 or newer.

```sh
go get fita.sh/go@v0.2.0           # and fita.sh/go/tracing@v0.2.0, with the traces
```

The module path is Fita's domain, and not GitHub's: `fita.sh/go` answers `go get` by pointing to the mirror `github.com/Transmuta/fita-go`, where the code lives. If the code moves one day, the path stays the same, and nothing breaks for anyone using it.

```go
func main() {
	fita.Init(fita.Options{Service: "checkout"}) // the secret key comes from FITA_KEY
	defer fita.Close(2 * time.Second)
	defer fita.Recover()
	slog.SetDefault(fita.Logger())

	log.Fatal(http.ListenAndServe(":8080", fitahttp.Handler(routes())))
}

func checkout(w http.ResponseWriter, r *http.Request) {
	ctx := fita.WithUser(r.Context(), user(r).ID)
	gateway := fita.Variant(ctx, "payment-gateway", "old")
	slog.InfoContext(ctx, "charging", "order", order(r), "gateway", gateway)

	if err := charge(ctx, order(r), gateway); err != nil {
		fita.CaptureError(ctx, err, fita.Fields{"order": order(r)})
		w.WriteHeader(http.StatusBadGateway)
	}
}
```

Nothing is captured without a line of code: each part is turned on explicitly.

- **Logs:** `fita.Debug/Info/Warn/Error(ctx, message, fields)`, and what the app writes through `log/slog` with `slog.SetDefault(fita.Logger())`: slog keeps writing where it wrote (stderr, or the handler the app already had), and Fita receives it too, from the SDK's `LogLevel` up. To put Fita next to a handler of your choice, use `fita.SlogHandler(next)`. zap and zerolog have their own modules (below). An error goes whole in a field, with its type, its causes and the driver's code: `fita.Error(ctx, "charge failed", fita.Err(err))`, or `slog.Error("charge failed", "error", err)`. A line written alone as JSON through `log` or `slog` (`{"message":"order paid","severity":"warning","order":88231}`) becomes that message, with its level and its fields. A loop that logs without stopping is capped at 10,000 logs every 5 s, with warnings and errors counted apart, and a log says how many were dropped (`Options.Burst`).
- **Errors:** `fita.CaptureError(ctx, err, fields)`, with the `errors.Unwrap` and `errors.Join` chain and the caller's stack. Go has no single place to catch the panics of the whole process: `defer fita.Recover()` in `main` and at the start of each goroutine sends the panic, waits up to 2 s and lets the process end as it would without the SDK (with 2 and the stack on stderr). The same error, in the same request, goes only once, whether it comes from `CaptureError`, `Recover` or the middleware. The code and the names that the system or the database driver put on it go as fields (`error.code: 23505`, `error.constraint`, `error.table`), and never the values of the row (pgx's `Detail`). `Options.IgnoreErrors` leaves out the ones with a text in the message or in `Type: message`, and `IgnoreErrorPatterns`, the ones an expression finds.
- **The request's context:** `fita.WithFields(ctx, fita.Fields{"tenant": "acme"})` puts fields on every log and error made with the `ctx` it returns; nested ones add up, and the call's own fields win. The last 50 steps of the request (its logs, with the level and the message, and its outgoing calls through `fitahttp.Client`, with the method, the address without the query and the status) go with its error as breadcrumbs. The path of a call goes without what can be a secret (all of it in a Slack, Discord, Teams or Telegram webhook, and any segment that looks like a token, an email or an id); `Breadcrumbs{FullPaths: true}` keeps it whole, and `Breadcrumbs{Disabled: true}` turns the steps off. They belong to each request, never to the process: a request in the middleware, a `WithUser` or a `WithFields` outside one (a job) and a wrapped function handler.
- **Requests (`fita.sh/go/fitahttp`):** `fitahttp.Handler(mux)` puts the request's user and flags in the `ctx` (a `fita.WithUser` inside the handler holds for the whole request), recovers the panic, sends the error, writes the stack to the server's log as `net/http` would and responds 500, with the server still up. The error carries the method and the route's template (`/orders/{id}`), never the address. If the response already started, the panic goes on to `net/http`, which closes the connection, as without the SDK. It measures the duration of each request (below). With the traces on, the request becomes a span (unless the app already has `otelhttp` around it). `fitahttp.Client()` and `fitahttp.Transport(base)` make each outgoing call a step of the request and a span, and only send the `traceparent` to the addresses in `Options.TracePropagationTargets` (or named for that client alone: `fitahttp.Client("api.shop.com")`), and to none by default. A health probe, the metrics scrape (`/health`, `/healthz`, `/ready`, `/readyz`, `/livez`, `/metrics`, and the ones in `IgnorePaths`) and a GET to a static file become neither a trace nor a point of the duration; `TraceRoutine` and `TraceStaticAssets` keep them.
- **Database (`fita.sh/go/fitasql`):** `fitasql.Open("pgx", dsn)` (or `fitasql.OpenDB(connector, "postgresql")`) measures each query made inside a span, with the SQL text and the error, and never the parameter values nor the ones written by hand in the text. `sql.Conn.Raw` now receives the wrapped connection.
- **Flags:** `fita.Flag(ctx, name, fallback)` and `fita.Variant(ctx, name, fallback)` answer right away, with the rules in memory. To wait for the rules at startup, use `fita.Ready(5 * time.Second)`. After `fita.Close`, they go on with the last rules. The rules by property, company, email and device read what the app says of the user: `fita.WithUser(ctx, id, fita.Traits{Company: "Shop X", Properties: fita.Fields{"plan": "pro"}})`; the device comes from the request's `User-Agent`. With nobody signed in (`""`), `WithUser` returns the same `ctx`. `fita.BrowserFlags(ctx)` gives the flags Fita marks for the browser, already decided, for the page to start with them (the browser SDK's `bootstrap`); `html/template` escapes them on its own, and `fita.HTMLJSON(v)` does it anywhere else. `fita.AllFlags(ctx)` gives every flag, the server's too: do not put it in a page.
- **Analytics:** `fita.Track(ctx, event, properties)` and `fita.Identify(ctx, id, fita.Traits{Email: ..., Company: ..., Properties: ...})`. The properties only decide flags: to also see one on the person's page, name it in `Options.KeepProperties`. An event goes with the route of its request as its page.
- **Heartbeats:** `fita.WithHeartbeat("backup-nightly", job)` runs a job and says how it went, with how long it took; `fita.Heartbeat("backup-nightly")` only says that it ran (and `fita.Failed`, that it did not go well). It goes as the Sentry check-in, so the heartbeat with that slug in Monitors has to accept it (an option in it, off by default).
- **Spans of your own:** `fita.Span(ctx, "charge", func(ctx context.Context) error { ... }, fita.Fields{"gateway": "pix"})` measures a block inside the request's trace; without the traces, it only runs the function.
- **Function handlers (AWS Lambda):** `lambda.Start(fita.WrapHandler(handle))`. Before it answers, it waits up to 2 s for what the call sent, and the error or the panic that escapes goes as not handled.
- **Metrics:** `fita.Metric(name, value, labels, options...)`, and the process and request ones on their own (below).
- **Traces (`fita.sh/go/tracing`):** an app without OpenTelemetry calls `tracing.Start(tracing.Options{})`; one that already has it adds `tracing.SpanProcessor()` to its `TracerProvider`, and there is a single one. **A request with an error always goes whole**, sampled or not: with `SampleRate` below 1 (or `FITA_SAMPLE_RATE`, which wins over everything), a span of a sampled trace goes out when it ends, and one of an unsampled trace stays in memory until the trace ends, and goes if any span had an error. An error is the error status, `error.type`, the `exception` event or a server 5xx. There are caps (1,000 spans per trace, 1,000 traces waiting, 50,000 spans kept in total, 60 s of waiting): past one of them, the trace without an error is left out and the SDK warns once. The sampling goes by the `trace_id`, with the same threshold in every language; the `sampled` mark of a `traceparent` from outside does not decide (the browser marks them all). OpenTelemetry belongs to the app: the module asks for the minimum version (v1.47.0), and the app upgrades whenever it wants.
- **The end of the process:** Go tells nobody when `main` ends, hence the `defer fita.Close(2 * time.Second)`. On serverless, without `WrapHandler`, call `fita.Flush(2 * time.Second)` at the end of the function. With `Options.HandleSIGTERM`, the SDK waits up to 2 s for the sending on `SIGTERM` and the process ends by the signal; turn it on only if the app does not handle `SIGTERM` with `signal.Notify`.

## Metrics

```go
fita.Metric("queue.emails", float64(len(queue)), nil)                     // the last value of the minute
fita.Metric("orders", 1, fita.Labels{"gateway": "pix"}, fita.Counter)     // the sum of the calls
fita.Metric("charge.duration", 0.84, nil, fita.Histogram, fita.Unit("s")) // for the p95
```

The SDK adds up in the process and sends one point per combination of labels every minute: calling it on every request is cheap (less than 0.2 µs and no allocations, with constant text labels). What changes on each one (the order id, the email) cannot be a label: past 500 combinations per metric, the new ones add up in a single row, and the SDK warns on stderr.

On their own, with OpenTelemetry's names:

- **the requests:** `http.server.request.duration`, in seconds, by method, route and status, without needing the traces, through `fitahttp.Handler`, `fitagin` and `fitaecho`. The route is the template (`/orders/{id}`), and the address is never sent. In `net/http`, the template is the `http.ServeMux` pattern, which Go records on the `*http.Request`: if one of the app's middlewares swaps the request on the way (`r.WithContext`), put one more `fitahttp.Handler` right around the mux, and the request is still counted only once. A connection the app takes over (a websocket) is not measured;
- **the process:** `process.cpu.utilization`, `process.memory.usage`, `go.memory.used`, `go.goroutine.count` and `go.gc.duration` (the GC pauses, with the value approximated by the bucket the runtime counts them in). The standard library does not give the process's memory outside Linux, nor the CPU on Windows, and there those are not sent. In a function (Lambda, Cloud Run), none are sent.

The metrics count toward the plan's GB, 30 bytes per point (a histogram, one point per bucket): the process ones add up to about 25 MB per month per process, and each route in use, up to 20 MB. `Metrics: "app"` (or `FITA_METRICS=app`) keeps only the ones from `fita.Metric`, and `off` turns them all off. In a function, `fita.Flush` sends the app's and the requests'.

## Integrations with third-party libraries

Each one is a separate module, which depends only on its own library (the version in `go.mod` is the minimum, and the app upgrades whenever it wants). `fita.sh/go` still has no dependencies.

| Module | For | How to connect it |
|---|---|---|
| `fita.sh/go/fitazap` | zap (v1.27 or newer) | `zap.New(zapcore.NewTee(core, fitazap.Core()))`, and `fitazap.Context(ctx)` in a field for the log to carry the user, the flags and the trace |
| `fita.sh/go/fitazerolog` | zerolog (v1.33 or newer) | `zerolog.MultiLevelWriter(os.Stderr, fitazerolog.Writer())`, and `logger.Hook(fitazerolog.Hook())` with `.Ctx(ctx)` on the event. zerolog writes an error as its message only |
| `fita.sh/go/fitagin` | gin (v1.10 or newer) | `r.Use(fitagin.Middleware())`, after `gin.Recovery`. The route in the metrics and the traces is gin's (`/orders/:id`) |
| `fita.sh/go/fitaecho` | echo v5 | `e.Use(fitaecho.Middleware())`. The route is echo's (`/orders/:id`) |

chi uses `net/http`: use `fitahttp.Handler` as one of its middlewares (`r.Use(fitahttp.Handler)`), and the route is chi's, which it records in the request's `Pattern`, as `http.ServeMux` does. fiber has no module: it runs on fasthttp, and not on `net/http`, and reuses each request's context after the handler ends, which makes it fragile to carry the user and the flags through the `ctx` as the rest of the SDK does.

## Configuration

`fita.Options` has `Key`, `Region` (the key's always stands; if the two do not match, the SDK warns), `Service` (without it, `OTEL_SERVICE_NAME`, and then the last part of the path of the `main` package written into the binary), `Env` (in `development` the SDK writes to stderr what it would send, and does not send it), `Release`, `Host`, `LogLevel` (info in production, debug outside it), `SampleRate`, `Metrics` (`all`, `app` or `off`), `Batch` (1 s, 500 items or 1 MB, which are also the cap), `Burst`, `FlagsInterval` (30 s, from 1 s to 1 h), `IgnoreErrors` and `IgnoreErrorPatterns`, `Breadcrumbs`, `KeepProperties`, `IgnorePaths`, `TraceRoutine`, `TraceStaticAssets`, `TracePropagationTargets` and `TracePropagationPatterns`, `Redact`, `BeforeSend`, `BufferBytes` and `Disabled`. The environment variables (`FITA_KEY`, `FITA_REGION`, `FITA_SERVICE`, `FITA_ENV`, `FITA_RELEASE`, `FITA_HOST`, `FITA_LOG_LEVEL`, `FITA_SAMPLE_RATE`, `FITA_METRICS`, `FITA_ENABLED`, `FITA_TRACE_ROUTINE`, `FITA_IGNORE_STATIC_ASSETS`, `FITA_TRACE_PROPAGATION_TARGETS`) win over the code, and the paths in `FITA_IGNORE_PATHS` join the ones in it. The documentation's `enabled` is `Disabled` here, the other way around: in Go, the zero value of a field has to be the default, and the default is on.

## Versions in the mirror

The `fita-go` mirror has one module per folder, each with its own tag, as Go requires for modules in the same tree: `v0.2.0` is `fita.sh/go` (with `fitahttp` and `fitasql` inside), and `tracing/v0.2.0`, `fitazap/v0.2.0`, `fitazerolog/v0.2.0`, `fitagin/v0.2.0` and `fitaecho/v0.2.0` are the others. Each module gets a new version on its own, when it changes.

Password, token, key, `authorization` and cookie become `[redacted]` before sending, in the field and in the text (the `Bearer …`, a JWT, the `?token=…` of an address). What cannot be a secret stays: `hasPassword: true`, and a count of tokens (`prompt_tokens: 812`). To let another field through, name it exactly: `RedactOptions{Allow: []string{"token_count"}}`. Its value then goes to Fita in the clear, and the SDK says so once when the name is a credential's; a `Bearer …` and a JWT are hidden even then. This also holds for an object the app writes into the text: in a `fmt.Sprintf("login %+v", order)` or with the JSON in the message, the value goes by the field name, with the same options. The `%v` of a struct does not have the names (`{ana s3cret}`), and there is no way to know there: use `%+v` or send the object in a field. The field name goes through the same redaction. The email stays: to not send it, add the field (`RedactOptions{Fields: []string{"email"}}`) or use `BeforeSend`. CPF, CNPJ and card numbers also become `[redacted]` by default, by field name and by format; `RedactOptions{DisablePatterns: true}` turns off the search by format. The key does not show up in the SDK's warnings or in the `%v`, `%+v` or `%#v` of the client and of `fita.Options` (in a panic, in a log); the exception is one of the app's structs that keeps the `Options` in an unexported field, where `fmt` does not call their method. The full documentation is at https://fita.sh/docs/sdk.

What a database driver or an ORM writes in a text loses its values too, and no option lets them through: the password of a connection address (`postgres://shop:password@db/shop`), the row a database quotes in its error (`Key (email)=(…)`), and the query an ORM logs in debug (GORM, pgx's `tracelog`, MongoDB's driver), which keeps its shape. Some values can't be told from the rest, and are sent: one written with no quotes in a query (`where name = ana`), one between double quotes when neither the text (a table between backticks) nor the error says that the database is MySQL, nor that GORM wrote it (its `slog` logger, on SQLite, in a query that failed), a `select` with no table after a bracket (`[db] select 'ana', 41`), the names of the fields of a MongoDB document, and what your own code writes in an error or a log.

Some secrets can't be told from the rest either, and are sent: a token known only by its look (`sk_live_…`, `ghp_…`) with no secret name before it, `Basic …` in the middle of a text, one after a space with fewer than 16 characters or without a letter or a digit in it (`password: hunter2x9`), the one in `(code=…`, a token that was cut, and the rest of an address password that starts with a number and a `/`, or has an `@` and then a `/`, without being encoded. Inside the query of a span, a name you added in `RedactOptions.Fields` may lose only the numbers of its value.
