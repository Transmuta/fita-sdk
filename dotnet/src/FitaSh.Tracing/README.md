# FitaSh.Tracing

[Fita](https://fita.sh)'s traces through OpenTelemetry.

If the app has no OpenTelemetry, one step: the requests that come into ASP.NET Core and the ones that go out through `HttpClient`, which .NET itself already measures, without an instrumentation package. So do the libraries that measure themselves: Npgsql, MySqlConnector, MongoDB.Driver, RabbitMQ.Client and MassTransit.

```csharp
using FitaSh;

builder.AddFita();
builder.AddFitaTracing();                          // or AddFitaTracing(t => t.AddSource("MyApp"))
```

If the app already sets up OpenTelemetry, Fita's processor goes into the app's `TracerProvider`, and there is still a single OpenTelemetry:

```csharp
builder.Services.AddOpenTelemetry().WithTracing(tracing => tracing
    .AddAspNetCoreInstrumentation()
    .AddFita());
```

- Spans go out through the queue, the key and the redaction of `FitaSh`, and the SDK's own requests run outside tracing. The request's span carries the user (`enduser.id`) and the variant of each flag (`flag.<name>`), and the logs and errors made there carry the `trace_id`.
- **The `traceparent` goes only to the addresses you name**, and to none by default, so that the trace's id does not reach every company the app calls: `o.TracePropagationTargets = ["api.example.com", "https://internal.example.com/v1"]` (or `FITA_TRACE_PROPAGATION_TARGETS`, with commas). A message in your own queue always carries it. This is for `builder.AddFitaTracing()`; an app that sets up its own OpenTelemetry decides the propagation there.
- Health probes, the metrics scrape and static files do not become traces, with whatever happens inside them. The address of an outgoing call goes without the query and without what can be a secret in the path (a webhook, a token, an e-mail).
- Sampling: `FITA_SAMPLE_RATE`, which wins over everything, then the `SampleRate` of `Fita.Init` (or `Fita:SampleRate`), then the `AddFita(sampleRate: 0.1)` here. Sampling is by `trace_id`, the same in every language, and the sampled flag of a `traceparent` that arrives from outside does not decide (browsers and phones send every `traceparent` marked as sampled). The child of a span of this process follows its parent. Without any fraction, sampling is the app's.
- **A request with an error always goes whole**, whatever the fraction. A sampled trace goes out span by span; an unsampled one waits: if any span has an error, it goes whole (what was waiting and what ends later); if this process's root span ends without an error, it leaves the memory without being sent. An error is the `Error` status, the `error.type` attribute, the `exception` event or a server span with an `http.response.status_code` of 500 or above (a client that received a 5xx does not count by the status).
- The limits of the waiting: 1,000 spans per trace, 1,000 traces waiting, 50,000 spans held in total and 60 s. Past any of them, the trace that is waiting is left out and the SDK warns. `Fita.Flush` and `Fita.Close` do not send a trace without an error that is still waiting.
- One Fita processor per process: use `builder.AddFitaTracing()` or `.AddFita()`, not both.
- OpenTelemetry belongs to the app: the package asks for `[1.15.3, 2.0)`, and the app moves up within the range whenever it wants. EF Core and SqlClient do not emit `Activity` by themselves: they come in through the OpenTelemetry instrumentation of each one, in `configure`.

The full documentation is at https://fita.sh/docs/sdk.
