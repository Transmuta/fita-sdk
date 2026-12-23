# fita.sh/go

The [Fita](https://fita.sh) SDK for Go: logs, errors, metrics, Analytics and Flags, in a module with no dependencies (only the standard library). It requires Go 1.26 or newer.

```sh
go get fita.sh/go@v0.1.0           # and fita.sh/go/tracing@v0.1.0, with the traces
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

- **Logs:** `fita.Debug/Info/Warn/Error(ctx, message, fields)`, and what the app writes through `log/slog` with `slog.SetDefault(fita.Logger())`: slog keeps writing where it wrote (stderr, or the handler the app already had), and Fita receives it too, from the SDK's `LogLevel` up. To put Fita next to a handler of your choice, use `fita.SlogHandler(next)`. zap and zerolog have their own modules (below).
- **Errors:** `fita.CaptureError(ctx, err, fields)`, with the `errors.Unwrap` and `errors.Join` chain and the caller's stack. Go has no single place to catch the panics of the whole process: `defer fita.Recover()` in `main` and at the start of each goroutine sends the panic, waits up to 2 s and lets the process end as it would without the SDK (with 2 and the stack on stderr). The same error, in the same request, goes only once, whether it comes from `CaptureError`, `Recover` or the middleware.
- **Requests (`fita.sh/go/fitahttp`):** `fitahttp.Handler(mux)` puts the request's user and flags in the `ctx` (a `fita.WithUser` inside the handler holds for the whole request), recovers the panic, sends the error, writes the stack to the server's log as `net/http` would and responds 500, with the server still up. If the response already started, the panic goes on to `net/http`, which closes the connection, as without the SDK. It measures the duration of each request (below). With the traces on, the request becomes a span (unless the app already has `otelhttp` around it). `fitahttp.Client("api.shop.com")` and `fitahttp.Transport(base, hosts...)` make each outgoing call a span, and only send the `traceparent` to the hosts the app names.
- **Database (`fita.sh/go/fitasql`):** `fitasql.Open("pgx", dsn)` (or `fitasql.OpenDB(connector, "postgresql")`) measures each query made inside a span, with the SQL text and the error, and never the parameter values. `sql.Conn.Raw` now receives the wrapped connection.
- **Flags:** `fita.Flag(ctx, name, fallback)` and `fita.Variant(ctx, name, fallback)` answer right away, with the rules in memory. To wait for the rules at startup, use `fita.Ready(5 * time.Second)`. After `fita.Close`, they go on with the last rules.
- **Analytics:** `fita.Track(ctx, event, properties)` and `fita.Identify(ctx, id, fita.Traits{Email: ..., Company: ...})`.
- **Metrics:** `fita.Metric(name, value, labels, options...)`, and the process and request ones on their own (below).
- **Traces (`fita.sh/go/tracing`):** an app without OpenTelemetry calls `tracing.Start(tracing.Options{})`; one that already has it adds `tracing.SpanProcessor()` to its `TracerProvider`, and there is a single one. **A request with an error always goes whole**, sampled or not: with `SampleRate` below 1 (or `FITA_SAMPLE_RATE`, which wins over everything), a span of a sampled trace goes out when it ends, and one of an unsampled trace stays in memory until the trace ends, and goes if any span had an error. An error is the error status, `error.type`, the `exception` event or a server 5xx. There are caps (1,000 spans per trace, 1,000 traces waiting, 50,000 spans kept in total, 60 s of waiting): past one of them, the trace without an error is left out and the SDK warns once. The sampling goes by the `trace_id`, with the same threshold in every language; the `sampled` mark of a `traceparent` from outside does not decide (the browser marks them all). OpenTelemetry belongs to the app: the module asks for the minimum version (v1.47.0), and the app upgrades whenever it wants.
- **The end of the process:** Go tells nobody when `main` ends, hence the `defer fita.Close(2 * time.Second)`. On serverless, call `fita.Flush(2 * time.Second)` at the end of the function. With `Options.HandleSIGTERM`, the SDK waits up to 2 s for the sending on `SIGTERM` and the process ends by the signal; turn it on only if the app does not handle `SIGTERM` with `signal.Notify`.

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
| `fita.sh/go/fitazerolog` | zerolog (v1.33 or newer) | `zerolog.MultiLevelWriter(os.Stderr, fitazerolog.Writer())`, and `logger.Hook(fitazerolog.Hook())` with `.Ctx(ctx)` on the event |
| `fita.sh/go/fitagin` | gin (v1.10 or newer) | `r.Use(fitagin.Middleware())`, after `gin.Recovery`. The route in the metrics and the traces is gin's (`/orders/:id`) |
| `fita.sh/go/fitaecho` | echo v5 | `e.Use(fitaecho.Middleware())`. The route is echo's (`/orders/:id`) |

chi uses `net/http`: use `fitahttp.Handler`, and the route shows up in the metrics if the router records it in the request's `Pattern`, as `http.ServeMux` does. fiber has no module: it runs on fasthttp, and not on `net/http`, and reuses each request's context after the handler ends, which makes it fragile to carry the user and the flags through the `ctx` as the rest of the SDK does.

## Configuration

`fita.Options` has `Key`, `Region` (the key's always stands; if the two do not match, the SDK warns), `Service` (without it, `OTEL_SERVICE_NAME`, and then the last part of the path of the `main` package written into the binary), `Env` (in `development` the SDK writes to stderr what it would send, and does not send it), `Release`, `Host`, `LogLevel` (info in production, debug outside it), `SampleRate`, `Metrics` (`all`, `app` or `off`), `Batch` (1 s, 500 items or 1 MB, which are also the cap), `Redact`, `BeforeSend`, `BufferBytes` and `Disabled`. The environment variables (`FITA_KEY`, `FITA_REGION`, `FITA_SERVICE`, `FITA_ENV`, `FITA_RELEASE`, `FITA_HOST`, `FITA_LOG_LEVEL`, `FITA_SAMPLE_RATE`, `FITA_METRICS`, `FITA_ENABLED`) win over the code. The documentation's `enabled` is `Disabled` here, the other way around: in Go, the zero value of a field has to be the default, and the default is on.

## Versions in the mirror

The `fita-go` mirror has one module per folder, each with its own tag, as Go requires for modules in the same tree: `v0.1.0` is `fita.sh/go` (with `fitahttp` and `fitasql` inside), and `tracing/v0.1.0`, `fitazap/v0.1.0`, `fitazerolog/v0.1.0`, `fitagin/v0.1.0` and `fitaecho/v0.1.0` are the others. Each module gets a new version on its own, when it changes.

Password, token, key, `authorization` and cookie never leave the app: they become `[redacted]` before sending, with no option to release them, in the field and in the text (the `Bearer …`, a JWT, the `?token=…` of an address). This also holds for an object the app writes into the text: in a `fmt.Sprintf("login %+v", order)` or with the JSON in the message, the value goes by the field name, with the same options. The `%v` of a struct does not have the names (`{ana s3cret}`), and there is no way to know there: use `%+v` or send the object in a field. The field name goes through the same redaction. The email stays: to not send it, add the field (`RedactOptions{Fields: []string{"email"}}`) or use `BeforeSend`. CPF, CNPJ and card numbers also become `[redacted]` by default, and you can adjust that with `fita.Options{Redact: fita.RedactOptions{Allow: ..., DisablePatterns: true}}`. The key does not show up in the SDK's warnings or in the `%v`, `%+v` or `%#v` of the client and of `fita.Options` (in a panic, in a log); the exception is one of the app's structs that keeps the `Options` in an unexported field, where `fmt` does not call their method. The full documentation is at https://fita.sh/docs/sdk.
