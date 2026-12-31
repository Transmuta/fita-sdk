# fita-sh-tracing

Traces for the Ruby SDK of [Fita](https://fita.sh), an observability platform, through OpenTelemetry. It is a separate, optional gem: `fita-sh` still has no dependencies at all.

```ruby
# Gemfile
gem "fita-sh", "~> 0.2.0"
gem "fita-sh-tracing", "~> 0.2.0"
```

OpenTelemetry belongs to the app: this gem asks for a version range (`opentelemetry-api >= 1.8, < 2` and `opentelemetry-sdk >= 1.10, < 2`), and you update OpenTelemetry in your normal flow, without waiting for a release of ours. It only uses OpenTelemetry's public API, and the app ends up with a single OpenTelemetry.

## An app that already has OpenTelemetry

Add Fita's processor to the OpenTelemetry the app already sets up:

```ruby
require "fita/tracing"

OpenTelemetry::SDK.configure do |c|
  c.add_span_processor(Fita::Tracing.processor)
  c.use "OpenTelemetry::Instrumentation::Net::HTTP" # and the others the app already uses
end
OpenTelemetry.tracer_provider.sampler = Fita::Tracing::Sampler.new # Fita's sampling (see below)
Fita.init
```

Without Fita's sampler, the app's applies: with OpenTelemetry's default, every trace is sent, and `sample_rate` changes nothing.

## An app without OpenTelemetry

```ruby
require "fita/tracing"

Fita.init(sample_rate: 0.1) # 10% of the requests; FITA_SAMPLE_RATE wins over the code
Fita::Tracing.start
```

`start` also turns on the OpenTelemetry instrumentations in the bundle (`opentelemetry-instrumentation-net_http`, `-faraday`, `-redis`, `-pg`, `-active_record`, `-sidekiq`…), like OpenTelemetry's `use_all`, only for the libraries that are present; the Rack ones are left out, because the request already belongs to `Fita::Rack`. `start(instrument: false)` turns on none of them.

## Sampling and traces with an error

A request with an error always becomes a whole trace, even when it is not sampled. Fita's sampler records every span and only decides the `sampled` flag; a sampled trace goes out as each span ends, and an unsampled one waits: if any span had an error, it is sent whole (what was waiting and what ends later); if the request ends without any error, it leaves memory without being sent.

- **Sampling** is by `trace_id`, not by a random number: its last 52 bits, compared with the fraction, the same cut in every Fita SDK. Two services with the same fraction decide the same for the same trace.
- **The caller's `traceparent` does not decide:** a trace that comes from outside is sampled here, because browsers and phones send every `traceparent` marked as sampled. A child of another span in this process follows its parent.
- **An error** is the `ERROR` status, the `error.type` attribute, the `exception` event or a server span with `http.response.status_code` (or the old `http.status_code`) of 500 or above. A 5xx received by a client call only counts if the span has the `ERROR` status.
- **The waiting limits:** 1,000 spans per trace, 1,000 traces waiting, 50,000 spans held in total and 60 s of waiting; the decision on the last 10,000 traces is remembered, for spans that end after the request. Past a limit, the trace is decided by what it has seen so far (it is sent if it has had an error; otherwise, it is left out), and the SDK warns once per limit. `flush` and `close` do not send a trace still waiting without an error.
- **The fraction** comes from `FITA_SAMPLE_RATE`, then from the `sample_rate` of `Fita.init`, then from `start(sample_rate:)`; with none of them, 1 (every trace is sent and nothing waits).

## Between your services

The `traceparent` goes only to the addresses in `trace_propagation_targets`, in `Fita.init` (or `FITA_TRACE_PROPAGATION_TARGETS=api.example.com,*.internal.example`), and to none by default, so the trace's id does not go to other companies. Name your own services, or each one starts a trace of its own. A job in the app's queue (ActiveJob, Sidekiq) always continues the trace of whoever queued it. In an app with its own OpenTelemetry, where the `traceparent` goes is the app's, unless it sets `OpenTelemetry.propagation = Fita::Tracing::Propagator.new`.

## The request

With or without OpenTelemetry in the app, each request becomes a span through the middleware of `fita-sh`: in Rails, the Railtie already puts it at the top of the stack; outside Rails (Sinatra, Hanami), `use Fita::Rack` in `config.ru`.

- The span continues the caller's trace, when a `traceparent` arrives.
- Logs and errors inside the request carry the `trace_id`, and both the active span and the request's root span carry the user from `Fita.with_user` (`enduser.id`) and the variant of each flag looked up (`flag.<name>`), which is what lets Fita compare errors and slowness by variant.
- **A span of your own:** `Fita.span("load the cart", items: 3) { ... }`, with the block's error on it. End the block with `.load` if it is an ActiveRecord query: a relation only runs when it is read.
- **Left out:** the health probes, the metrics scrape and the static files, with everything they start (`ignore_paths`, `trace_routine` and `ignore_static_assets` in `Fita.init`).
- **Outgoing calls, databases and the like:** install the OpenTelemetry instrumentation (`opentelemetry-instrumentation-net_http`, `-faraday`, `-redis`, `-pg`…): `start` turns it on by itself, and an app with its own OpenTelemetry turns it on in `OpenTelemetry::SDK.configure`. They do not come along so that the gem brings in less third-party code.
- **In Rails, with no extra gem:** the route names the request's span (`GET /orders/:id`), and an ActiveRecord query without its own instrumentation becomes a span through ActiveSupport notifications, with the text without the values. A job (ActiveJob, Sidekiq) becomes a trace when its own instrumentation is not installed.
- **Nothing new on the network:** the spans go out through the queue, the key and the redaction of `fita-sh`. A `?token=` in a URL becomes `[redacted]`, and so does what can be a secret in the path of an outgoing call (a webhook, a token, an e-mail); the line of code that `error_highlight` puts in the stack does not leave, and the SDK's own requests do not become spans.

A defect here never reaches the app.
