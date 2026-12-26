# fita_sh_tracing

The traces of the [Fita](https://fita.sh) SDK for Elixir, through OpenTelemetry. It is a separate, optional package: `fita_sh` still has no dependencies at all.

OpenTelemetry belongs to the app: this package asks for a range (`opentelemetry_api ~> 1.5` and `opentelemetry ~> 1.7`), and you update OpenTelemetry in your own normal flow, without waiting for a release of ours. That is why the package only uses OpenTelemetry's public API and doesn't touch its configuration: it is the app that tells OpenTelemetry to deliver the spans to Fita.

```elixir
# mix.exs
{:fita_sh, "~> 0.1.0"},
{:fita_sh_tracing, "~> 0.1.0"}
```

```elixir
# config/config.exs
config :opentelemetry,
  traces_exporter: :none,
  processors: [{FitaSh.Tracing.Processor, %{}}],
  sampler: {FitaSh.Tracing.Sampler, %{}}
```

If you already use OpenTelemetry with other processors, just add `{FitaSh.Tracing.Processor, %{}}` to its list: it is the same OpenTelemetry, a single one. Without Fita's processor in the list, the package warns once through the `Logger` and carries on, without taking anything down.

With that:

- each request that **Bandit** (Phoenix's default server) receives becomes a span, which continues the caller's trace when the `traceparent` comes with it; with Cowboy, Phoenix's endpoint opens the span;
- whatever the app has of **Phoenix** (the route names the span), **LiveView** (`mount`, `handle_params`, `handle_event`), **Ecto** (each query, with the SQL and without the parameters or the texts written in it), **Oban** (each job, in the trace of the request that queued it), **Finch** and **Req** (the HTTP calls) and **Tesla** (with `Tesla.Middleware.Telemetry`) joins the trace on its own, through the `:telemetry` events those libraries already emit, with no new dependency. A query and an HTTP call from a task of the request (`Task.async`) join its trace; a loose query (Oban looking for jobs) doesn't become a trace;
- a library the app already instruments with one from OpenTelemetry (`opentelemetry_phoenix`, `opentelemetry_ecto`, `opentelemetry_oban`, `opentelemetry_finch`…) keeps that one, with no repeated span; any other OpenTelemetry instrumentation the app attaches joins the same trace;
- the logs and errors from inside the request carry the `trace_id`, and the active span and the request's root span carry the user of `FitaSh.with_user/2` (`enduser.id`) and the variant of each flag checked (`flag.<name>`), which is what lets Fita compare errors and slowness by variant.

**A job goes on in the trace of whoever queued it.** In the same node, on its own (the last 10,000 jobs are remembered). When the job can run in another node, or after a restart, put the trace in its `meta`:

```elixir
%{order: order.id} |> MyApp.Charge.new() |> FitaSh.Tracing.Oban.trace() |> Oban.insert()
```

A job from the Cron, or queued outside a trace, is a trace of its own.

**Between your services**, a call carries the `traceparent` only to the addresses in `trace_propagation_targets: ["api.example.com", "*.internal.example"]` in `fita_sh` (or `FITA_TRACE_PROPAGATION_TARGETS`), and to none by default, so the trace's id doesn't go to other companies. The `:telemetry` events can't change a call, so it goes in the client:

```elixir
Req.new(base_url: "https://api.example.com") |> FitaSh.Tracing.Req.attach()  # Req
plug FitaSh.Tracing.Tesla                                                    # Tesla, after BaseUrl
FitaSh.Tracing.headers(url)                                                  # Finch, :httpc and others
```

With OpenTelemetry's own instrumentation of the client, where the `traceparent` goes is up to it.

**The routine nobody is behind doesn't become a trace**, by default, whatever instruments it (this package or the app's own OpenTelemetry):

- the health probe and the metrics scrape (`/health`, `/healthz`, `/ready`, `/readyz`, `/livez`, `/metrics`, the paths under them, and the app's `ignore_paths`), and a GET to a static file (`ignore_static_assets`);
- the passes of Oban's plugins (the Stager, the Cron, the Pruner, the Lifeline), which `opentelemetry_oban` turns into one trace each: around 4,000 an hour on an app at rest. The job itself stays;
- a database query with no request or job behind it (the root span of a database client, as `opentelemetry_ecto` makes it).

The decision is the root span's, and everything inside goes with it, the error included. `trace_routine: true` in `fita_sh` (or `FITA_TRACE_ROUTINE=true`) keeps them all.

**The refusal of a validation isn't a failure.** An Ash action that returns an invalid input (`Ash.Error.Invalid`, the `Invalid Error` that `opentelemetry_ash` puts in the span's status) answers the person with a sentence, and nothing broke: the span goes without the error, with `refusal.type` (`invalid`) and `refusal.message` for whoever wants to filter. An exception that escapes the request with a status below 500 (`Plug.Exception`: an invalid parameter, a route that doesn't exist, the `plug_status` of your own exception) goes with its status, and not as a 500, with the exception in `refusal.type` and `refusal.message`.

The spans go out through `fita_sh`'s queue, key and redaction: a `?token=` in the URL becomes `[redacted]`, as in the logs, and the path of an outgoing call goes without what can be a secret (a webhook's, a token, an email, an id), unless `breadcrumbs: [full_paths: true]`. With `FitaSh.Tracing.Sampler`, the SDK's own requests don't become spans, and the fraction of requests that become traces comes from `FITA_SAMPLE_RATE`, which wins over `fita_sh`'s `sample_rate` (`FitaSh.init/1` or `config :fita_sh`), which wins over `%{rate: 0.1}` in the sampler and over `config :fita_sh_tracing, sample_rate: 0.1`; 1 by default. Sampling goes by the `trace_id` (the last 52 bits below the rate, the same cut in every language), and also applies to a request that arrives with the `traceparent`: the sampled mark that comes from outside doesn't decide, because the browser and the phone send every `traceparent` marked. Only the child of a span in this VM follows the parent.

**A request with an error always becomes a whole trace**: an unsampled span waits for the end of the trace and goes if any of its spans had an error, along with whatever still ends afterwards; if the root span ends with no error at all, the trace leaves memory without being sent. An error is the `:error` status, the `error.type` attribute, the `exception` event or a server span with `http.response.status_code` (or the old `http.status_code`) of 500 and up; a client span with 5xx only counts if it has the `:error` status. The wait has limits: 1,000 spans per trace, 1,000 traces waiting, 50,000 spans kept in all and 60 s, and the decision on the last 10,000 traces is remembered for a span that ends later. Past a limit, the trace is decided by what it has seen so far (it goes, if it already had an error; otherwise, it is left out), with one warning per limit. `FitaSh.flush/1` and `FitaSh.close/1` don't send a trace without an error that is still waiting.

The two packages go out together, with the same version: update both at once. A defect in this package never reaches the app.
