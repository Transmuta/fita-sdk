# fita-sh/fita-tracing

Traces for the [Fita](https://fita.sh) SDK for PHP, through OpenTelemetry. Each request becomes a trace, with its logs, errors and flags.

```sh
composer require fita-sh/fita:~0.1.0 fita-sh/fita-tracing:~0.1.0
```

```php
use FitaSh\Fita;
use FitaSh\Tracing\Tracing;

Fita::init(['service' => 'checkout', 'sample_rate' => 0.1]);
Tracing::start();   // on the web, the whole request becomes a trace
```

**On Laravel, you need none of this:** once installed, the package registers itself. The request becomes the root span (from the moment it arrived, named after the route, `GET /orders/{id}`), each database query becomes a child span (with `?` in the SQL, never the values, not even those written by hand in it), each queued job becomes a span that continues the trace of whoever dispatched it, each task of the scheduler becomes one too, and `Http::` gets the Guzzle middleware. On Octane, each request gets its own span. `'tracing' => false` in the `fita` config turns it off. **On Symfony**, the `FitaBundle` from `fita-sh/fita` turns on request tracing the same way, and a Messenger message continues the trace of whoever sent it.

- **On the web** (PHP-FPM, mod_php, `php -S`), `Tracing::start()` opens the request span from `$_SERVER`, continuing the caller's `traceparent`, and the SDK closes that span at the end of the request, with the response code. Logs and errors inside it carry the `trace_id`, and the span carries the user from `Fita::withUser` (`enduser.id`) and the variant of each flag that was evaluated (`flag.<name>`), which is what lets Fita compare errors and latency by variant. The `token` and other secrets in the URL become `[redacted]`.
- **A block of your own** is a span with `Fita::span('charge', fn () => charge($order))`.
- **The health probe, the metrics scrape and the static files** become no trace (`ignore_paths`, `trace_routine` and `ignore_static_assets`, in `fita-sh/fita`'s README).
- **Without the PECL `opentelemetry` extension** all of this works: the request span is opened through the OpenTelemetry API, with no automatic instrumentation. With the extension and OpenTelemetry's automatic instrumentations (PDO, curl, Laravel, Symfony…), their spans become children in the same trace.
- **In a worker** (Laravel Octane, RoadRunner, queues), each request or task becomes a span with `Tracing::request($server, fn () => ...)`, followed by `Fita::flush()` after each one.
- **An app that already has its own OpenTelemetry** adds Fita's processor to its own `TracerProvider`, instead of starting a second one, and calls `Tracing::start()` after registering its provider:

```php
$provider = new TracerProvider([$yourProcessor, new \FitaSh\Tracing\SpanProcessor()]);
```

OpenTelemetry belongs to the app, within a version range (`open-telemetry/api` `^1.8` and `open-telemetry/sdk` `^1.15`, tested at the lowest and the newest): you update it in your normal workflow, without waiting for a release of ours. The OpenTelemetry SDK asks for an installed PSR-18 HTTP client (Guzzle, which Laravel already includes, or Symfony's HttpClient), even if unused: spans go out through the queue, key and redaction of `fita-sh/fita`, with no second network path, and the SDK's own requests run outside tracing. No fault in here reaches the app.

## Guzzle

```php
$stack = \GuzzleHttp\HandlerStack::create();
$stack->push(\FitaSh\Tracing\Guzzle::middleware());
$http = new \GuzzleHttp\Client(['handler' => $stack]);
```

Each call becomes a client span, child of the span it was made in, with the method, the URL and the response code, and one of the last steps of the request's error. The URL goes without the password, the secrets in the query and what can be one in the path (a webhook's path, a token, an e-mail, an id); `'breadcrumbs' => ['full_paths' => true]` in `Fita::init` keeps the path whole. The `traceparent` is only sent to the targets the app names, in `trace_propagation_targets` of `Fita::init` or `Tracing::start` (or `FITA_TRACE_PROPAGATION_TARGETS`, comma-separated, which wins) or in `middleware([...])` itself: an exact host (`api.example.com`), the subdomains of one (`*.example.com`), the beginning of a URL (`https://api.example.com/v2`), `['regex' => '#...#']`, or `*` for all. With none, the call still becomes a span, but the trace id is not sent to any other service. The package does not depend on Guzzle: the middleware is only loaded by apps that use it. If the app already uses OpenTelemetry's Guzzle instrumentation, use one or the other.

## Sampling

`sample_rate` is the fraction of requests that become traces (`0.1` = 10%). `FITA_SAMPLE_RATE` wins over everything, the one in `Fita::init` wins over the one in `Tracing::start`, and with none set it is 1. **A request with an error is always sent in full:** the package records every span, holds the spans of each trace that was not sampled until the root span ends, and sends the whole trace if any span had an error; with no error, it sends nothing. An error is an error status, `error.type`, an `exception` event or a 5xx from the server (a 5xx the app receives from another service does not count). Sampling is based on the `trace_id`, with the same threshold in every language: two services with the same fraction make the same decision. The `sampled` flag of an incoming `traceparent` does not decide (browsers and phones set it on all of them); the child of a span in the same process follows its parent. Holding has caps (1,000 spans per trace, 1,000 traces waiting, 50,000 spans held in total, 60 s); past any of them, the trace without an error is left out, and the SDK warns once. `Fita::flush` does not send an error-free trace that is still waiting. An app with its own `TracerProvider` keeps its own sampling.

Full documentation is at https://fita.sh/docs/sdk.
