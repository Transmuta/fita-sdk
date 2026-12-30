# FitaSh

The .NET SDK for [Fita](https://fita.sh): logs, errors, metrics, Analytics and Flags, in one package with no dependencies (only the .NET library). It needs .NET 10 or later.

```sh
dotnet add package FitaSh --version 0.1.0                # the SDK
dotnet add package FitaSh.AspNetCore --version 0.1.0     # ASP.NET Core and ILogger
dotnet add package FitaSh.Tracing --version 0.1.0        # traces
dotnet add package FitaSh.Serilog --version 0.1.0        # (optional) the Serilog sink
dotnet add package FitaSh.NLog --version 0.1.0           # (optional) the NLog target
```

```csharp
using FitaSh;

var builder = WebApplication.CreateBuilder(args);
builder.AddFita(o => o.Service = "checkout"); // the key comes from Fita:Key or from FITA_KEY
builder.AddFitaTracing();

var app = builder.Build();

app.MapPost("/v1/checkout", (Order order, ILogger<Program> log) =>
{
    // the logged-in user (HttpContext.User) is already the request's user
    if (Fita.Flag("free-shipping", false)) ApplyFreeShipping(order);
    try
    {
        Charge(order);
        log.LogInformation("order {Order} charged", order.Id);
        return Results.Ok();
    }
    catch (GatewayException e)
    {
        Fita.CaptureError(e, new { order = order.Id });
        return Results.StatusCode(502);
    }
});
```

- **Logs:** `Fita.Debug/Info/Warn/Error(message, fields)`, with the fields in an anonymous object, a `Fields` or a dictionary, and what the app writes through `ILogger` (with `FitaSh.AspNetCore`, or the `builder.Logging.AddFita()` of `FitaSh.Extensions.Logging`), through Serilog (`FitaSh.Serilog`) or through NLog (`FitaSh.NLog`).
- **Errors:** `Fita.CaptureError(e, fields)`, or `Fita.Error("payment failed", e)` for a log with the error, with the chain of `InnerException`, the errors inside an `AggregateException`, the code and the names the database driver gives (`error.code`, `error.constraint`…, never the row's values), the request's last 50 steps (logs and outgoing calls) and the stack (file, line and function, never the value of a variable). An unhandled error is sent automatically, and the process ends as .NET would end it (on Linux, by `SIGABRT`: code 134); an error that escapes from a request is sent by `builder.AddFita()`.
- **Flags:** `Fita.Flag(name, fallback)` and `Fita.Variant(name, fallback)` answer right away, with the rules in memory. To wait for the rules at startup, `Fita.Ready(TimeSpan.FromSeconds(5))`. For a page, `Fita.ToHtmlJson(Fita.GetBrowserFlags())` writes in a `<script>` the flags marked for the browser; `Fita.GetAllFlags()` gives every one, for the server.
- **Analytics:** `Fita.Track(event, properties)` and `Fita.Identify(id, new Traits { Email = ..., Company = ..., Properties = new { plan = "pro" } })`. The properties decide the flags' rules here; only the ones named in `KeepProperties` go to Fita.
- **Heartbeats:** `await Fita.WithHeartbeat("nightly-report", RunAsync)` says how the job ended and how long it took; `Fita.Heartbeat("nightly-report")` says it by hand. The heartbeat needs the project-key option on, in Monitors.
- **Metrics:** `Fita.Metric(name, value, labels)`, plus the process and request ones, which are automatic (see below).
- **Configuration:** `Key`, `Service` (without it, `OTEL_SERVICE_NAME` and then the name of the entry assembly), `Env`, `Release`, `Region`, `LogLevel` (`info` in production, `debug` outside it), `SampleRate`, `Metrics` (`all`, `app` or `off`), `Batch` (1 s, 500 items, 1 MB, which are also the limits), `Redact`, `BeforeSend` and the ones in [More options](#more-options). The `FITA_*` variables win over the code. In `development`, the SDK writes to stderr what it would send, and does not send it.
- **The user:** in ASP.NET Core, the one in `HttpContext.User`, automatically; and inside `using (Fita.WithUser(id))`, the logs, errors, events and flags (and the tasks that start there) carry that user and the variant of each flag consulted. `Fita.WithUser(id, new Traits { Properties = ... })` gives the flags its properties, and `using (Fita.WithFields(new { order = 7 }))` puts fields in everything inside.
- **Traces:** `Fita.Span("calculate freight", () => ...)` measures a piece of the app. With `FitaSh.Tracing`, `builder.AddFitaTracing()` in one step, or `.AddFita()` on the `TracerProviderBuilder` of an app that already has OpenTelemetry; each request becomes a trace, with its user, flags, logs and errors, and a request with an error always goes whole, even with a low `SampleRate`. OpenTelemetry belongs to the app: the package asks for `[1.15.3, 2.0)`.
- **The end of the process:** at the normal end and on `SIGTERM`, the SDK waits up to 2 s for the sending. In a script, `Fita.Close()`.
- **AWS Lambda** and other platforms that freeze the process: `Fita.WrapHandler<Request, ILambdaContext, Response>(HandleAsync)` for the bootstrap, or `return Fita.RunHandler(() => HandleAsync(request))` inside the function's own method. The error is captured and thrown again, and everything is sent before the answer.

A function given to `Span`, `WithHeartbeat` or `RunHandler` is followed to the end of its `Task` or `ValueTask`. An `IQueryable` or `IAsyncEnumerable` only runs when it is read, and the SDK never reads it for you: call `ToListAsync` inside the function, or it counts as done before it ran (the SDK warns).

## More options

| Option | Variable | Default | |
|---|---|---|---|
| `Burst` | | 10,000 logs every 5 s | What goes over is dropped, and one log says how many. Warnings and errors count apart. `Burst.Max = 0` turns it off. |
| `IgnoreErrors`, `IgnoreErrorPatterns` | | none | Errors that do not go: a piece of `Type: message`, or a `Regex`. |
| `Breadcrumbs` | | on | The last steps on an error. `BreadcrumbFullPaths` keeps the whole path of outgoing calls, also in their spans. |
| `KeepProperties` | | none | The properties of the user that go to Fita. |
| `IgnorePaths` | `FITA_IGNORE_PATHS` | none | More paths without traces and request metrics, besides health probes and the metrics scrape. |
| `TraceRoutine` | `FITA_TRACE_ROUTINE` | `false` | Keeps the probes and the scrape. |
| `IgnoreStaticAssets` | `FITA_IGNORE_STATIC_ASSETS` | `true` | A `GET` of a script, a style, an image or a font has no trace nor request metric. |
| `TracePropagationTargets`, `TracePropagationPatterns` | `FITA_TRACE_PROPAGATION_TARGETS` | none | Your own addresses that receive the `traceparent` (see `FitaSh.Tracing`). |
| `FlagsInterval` | | 30 s | How often the flags' rules are read, from 1 s to 1 h. |

## Metrics

```csharp
Fita.Metric("queue.emails", queue.Count);                                       // the last value of the minute
Fita.Metric("orders", 1, new { gateway = "pix" }, MetricType.Counter);          // the sum of the calls
Fita.Metric("charge.duration", 0.84, type: MetricType.Histogram, unit: "s");    // for the p95
```

The SDK adds up in the process and sends one point per combination of labels every minute: calling it on every request is cheap. What changes on each one (the order id, the email) cannot be a label: past 500 combinations per metric, the new ones add up in a single series, and the SDK warns on stderr. A label is text, a number, true or false, or an `enum`.

Sent automatically, with OpenTelemetry's names:

- **requests:** `http.server.request.duration`, in seconds, by method, route and status, with `FitaSh.AspNetCore` and with no need for traces. The route is the template (`/orders/{id}`), and the URL is never sent;
- **the process:** `process.cpu.utilization`, `process.memory.usage`, `dotnet.gc.collections` (by generation), `dotnet.gc.last_collection.heap.size`, `dotnet.thread_pool.thread.count` and `dotnet.thread_pool.queue.length`. In a serverless function (Lambda, Azure Functions), they are not sent.

Metrics count towards the GB of your plan, 30 bytes per point (a histogram, one point per bucket): the process ones add up to about 10 MB a month per process, and each route in use, up to 20 MB. `o.Metrics = "app"` (or `FITA_METRICS=app`) keeps only the ones from `Fita.Metric`, and `off` turns them all off.

## What never leaves the app

Passwords, tokens, keys, `authorization` and cookies do not leave the app: they become `[redacted]` before sending. `true`, `false` and a count of tokens (`prompt_tokens = 812`) are not a secret, and go. `o.Redact.Allow` releases one exact name, whatever it is, with a warning; a `Bearer …` or a JWT in the middle of a text never goes. The password of a connection address or string, and the values of the row a database writes in its error (Postgres's whole `DETAIL`), never go either, whatever the options. The query a library logs in debug (Entity Framework Core, also with `EnableSensitiveDataLogging`, Npgsql, and the commands of `MongoDB.Driver`) loses its values too, and keeps its shape. Some values can't be told from the rest, and are sent: one written with no quotes in a query (`where name = ana`), one between double quotes when nothing says that the database is MySQL, one in a comment of a query or in a `select` with no table or a `call` after a bracket (`[db] select 'ana'`), the names of the fields of a MongoDB document, the parameters or a row logged alone by a library the SDK does not know, and what your own code writes in an error or a log. Nor are these secrets told from the rest of a text: `sk_live_…` or `Basic …` with no secret name beside it, one after a space with fewer than 16 characters or with no letter or no digit (`token: abc1`), a parameter right after a parenthesis with a name only an address gives (`(code=…`), a token that was cut, and an address password with an `@` and a `/` that are not encoded, or that starts with a number and a `/`. The same goes for an object the app writes in the text: the `ToString` of a record (`Login { Password = x, Id = 7 }`) or the JSON in the message lose the value by the field name, with the same options. CPF, CNPJ (the Brazilian documents) and card numbers also become `[redacted]` by default, and you can adjust that with `o.Redact.Allow` and `o.Redact.Patterns`. The full documentation is at https://fita.sh/docs/sdk.
