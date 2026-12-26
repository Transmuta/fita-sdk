# FitaSh.AspNetCore

[Fita](https://fita.sh) in ASP.NET Core, in one step. It only uses the ASP.NET Core framework, which the web app already has.

```csharp
using FitaSh;

var builder = WebApplication.CreateBuilder(args);
builder.AddFita(o => o.Service = "checkout"); // the key comes from Fita:Key (appsettings, user-secrets) or from FITA_KEY
var app = builder.Build();
```

- It turns the SDK on, adds Fita's `ILoggerProvider`, puts the middleware at the start of the pipeline (without `app.UseFita()`) and, when the host stops, waits up to 2 s for the sending.
- The configuration comes, from what wins to what loses: the `FITA_*` variables, the code, the `Fita` section of the app's configuration (`Fita:Key`, `Fita:Env`, `Fita:Service`, `Fita:SampleRate`, `Fita:Metrics`, `Fita:Batch:Interval`, `Fita:Redact:Fields`, `Fita:IgnorePaths`…) and, for the environment, the host's (`Development` becomes `development`, which writes to the console and does not send).
- An error that escapes from a request is sent only once, as unhandled, including one that `UseExceptionHandler` or the Development error page handles, and ASP.NET Core carries on as always (the page, the 500).
- The error carries the method and the route's template (`/orders/{id}`), never the address, with the request's user, fields and last steps, even when they were set deeper than where it was caught. An event tracked in the request goes with the route as its page. An error that escapes from a `BackgroundService` is sent too.
- The flag rules by device read the request's `User-Agent`.
- Health probes, the metrics scrape and static files become neither a trace nor a point of the request duration; `Fita:TraceRoutine`, `Fita:IgnoreStaticAssets` and `Fita:IgnorePaths` change that.
- The logged-in user (`HttpContext.User`) becomes the request's user, only by the id (the `NameIdentifier` or the `sub`), never the name or the email; a `Fita.WithUser` in the code wins over it. `Fita:AutoUser = false` turns this off.
- The duration of each request becomes a metric (`http.server.request.duration`, in seconds), by method, route and status, with or without traces, along with the process ones. The route is the template (`/orders/{id}`), and the URL is never sent. `Fita:Metrics = app` keeps only the ones from `Fita.Metric`, and `off` turns them all off; how much they weigh is in the `FitaSh` README.

If you set things up by hand, `builder.Services.AddFita(...)` and `app.UseFita()` still work. Traces are in `FitaSh.Tracing` (`builder.AddFitaTracing()`). The full documentation is at https://fita.sh/docs/sdk.
