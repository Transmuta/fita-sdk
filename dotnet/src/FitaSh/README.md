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
- **Errors:** `Fita.CaptureError(e, fields)`, with the chain of `InnerException` and the stack (file, line and function, never the value of a variable). An unhandled error is sent automatically, and the process ends as .NET would end it (on Linux, by `SIGABRT`: code 134); an error that escapes from a request is sent by `builder.AddFita()`.
- **Flags:** `Fita.Flag(name, fallback)` and `Fita.Variant(name, fallback)` answer right away, with the rules in memory. To wait for the rules at startup, `Fita.Ready(TimeSpan.FromSeconds(5))`.
- **Analytics:** `Fita.Track(event, properties)` and `Fita.Identify(id, email: ..., company: ...)`.
- **Metrics:** `Fita.Metric(name, value, labels)`, plus the process and request ones, which are automatic (see below).
- **Configuration:** `Key`, `Service` (without it, `OTEL_SERVICE_NAME` and then the name of the entry assembly), `Env`, `Release`, `Region`, `LogLevel` (`info` in production, `debug` outside it), `SampleRate`, `Metrics` (`all`, `app` or `off`), `Batch` (1 s, 500 items, 1 MB, which are also the limits), `Redact` and `BeforeSend`. The `FITA_*` variables win over the code. In `development`, the SDK writes to stderr what it would send, and does not send it.
- **The user:** in ASP.NET Core, the one in `HttpContext.User`, automatically; and inside `using (Fita.WithUser(id))`, the logs, errors, events and flags (and the tasks that start there) carry that user and the variant of each flag consulted.
- **Traces:** with `FitaSh.Tracing`, `builder.AddFitaTracing()` in one step, or `.AddFita()` on the `TracerProviderBuilder` of an app that already has OpenTelemetry; each request becomes a trace, with its user, flags, logs and errors, and a request with an error always goes whole, even with a low `SampleRate`. OpenTelemetry belongs to the app: the package asks for `[1.15.3, 2.0)`.
- **The end of the process:** at the normal end and on `SIGTERM`, the SDK waits up to 2 s for the sending. In a serverless function, `await Fita.FlushAsync()` at the end of the function; in a script, `Fita.Close()`.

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

Passwords, tokens, keys, `authorization` and cookies never leave the app, and neither does a `Bearer …` or a JWT in the middle of a text: they become `[redacted]` before sending, with no option to release them. The same goes for an object the app writes in the text: the `ToString` of a record (`Login { Password = x, Id = 7 }`) or the JSON in the message lose the value by the field name, with the same options. CPF, CNPJ (the Brazilian documents) and card numbers also become `[redacted]` by default, and you can adjust that with `o.Redact.Allow` and `o.Redact.Patterns`. The full documentation is at https://fita.sh/docs/sdk.
