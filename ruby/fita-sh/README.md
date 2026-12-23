# fita-sh

The Ruby SDK for [Fita](https://fita.sh), an observability platform that keeps logs, errors, traces, metrics, product analytics and feature flags in one place. No dependencies (only the standard library), Ruby 3.2 or later.

## Install

```ruby
# Gemfile
gem "fita-sh", "~> 0.1.0"            # and "fita-sh-tracing", with traces
```

## Quick start

Set `FITA_KEY` to the secret key of your Fita project.

**In Rails**, one initializer turns everything on; the rest comes through the Railtie (the middleware at the top of the stack, `Rails.logger` and semantic_logger, the errors from `Rails.error`, the jobs and the logged-in user):

```ruby
# config/initializers/fita.rb
Fita.init(key: ENV["FITA_KEY"], service: "api")
```

**Outside Rails** (Sinatra, Hanami, scripts), use `require "fita"` and `Fita.init`; in a Rack app, `use Fita::Rack` in `config.ru` sends the error that escapes the request.

```ruby
require "fita"

Fita.init(service: "checkout") # the secret key comes from FITA_KEY

def charge_order(order, user)
  Fita.with_user(user.id) do
    apply_free_shipping(order) if Fita.flag("free-shipping", false)
    begin
      charge(order)
      Fita.info("charged", order: order.id)
    rescue GatewayError => e
      Fita.capture_error(e, order: order.id)
      raise
    end
  end
end
```

## What it does

- **Logs:** `Fita.debug/info/warn/error(message, fields)`, plus what the app already writes through `Logger` (including `Rails.logger`), at the level the app configured. The gem does not load `logger`: it hooks into it when the app loads it. With semantic_logger (and rails_semantic_logger), `Fita.init` adds a Fita appender: the payload and the named tags become fields. The log keeps going where it went before.
- **Errors:** `Fita.capture_error(e)`, or without an argument inside a `rescue`. The cause (`e.cause`) goes along. Unhandled errors are sent automatically, and the process ends as it would without the SDK. In Rails, what Rails handles and reports (`Rails.error`, the 500 page) is also sent. The same error is sent only once, wherever it comes from.
- **Jobs:** an ActiveJob job (on GoodJob, Solid Queue, Sidekiq, Resque…) or a Sidekiq job that fails becomes an error, with the job's name. What the job handles (`retry_on`, `discard_on`) belongs to the app, and a `perform_now` called by the app returns the error to the app. A worker that forks per job (Resque) waits for the data to be sent at the end of each job, before `exit!`.
- **Flags:** `Fita.flag(name, fallback)` and `Fita.variant(name, fallback)` answer right away, with the rules in memory. To wait for the rules at startup, `Fita.ready(5)`.
- **Analytics:** `Fita.track(event, properties)` and `Fita.identify(id, email: ..., company: ...)`.
- **Metrics:** `Fita.metric(name, value, labels)`, plus the request and process metrics, which are automatic (see below).
- **The user:** inside the block of `Fita.with_user(id) { ... }`, logs, errors, events and flags carry the user, and so does a thread created inside it. In a request, the logged-in user is picked up automatically (the `current_user` of Devise and Warden, the `Current.user` of Rails 8), only the id and only when the app has already loaded it: the SDK does not query the database. A `with_user` in the code wins, and `Fita.init(capture_user: false)` turns this off.
- **Traces:** with the `fita-sh-tracing` gem, each request and each job become a trace, with their logs, errors and flags.
- **Puma, Unicorn and other servers that fork:** after the fork, the child brings the queue, the metrics and the threads up to date by itself, with no configuration.
- **The end:** at the end of the process and on `SIGTERM`, the SDK waits up to 2 s for what is left to be sent. In a script, `Fita.flush` or `Fita.close` at the end makes sure everything goes out. Timeouts are in seconds.

## Metrics

```ruby
Fita.metric("queue.emails", queue.size)                                  # the last value of the minute
Fita.metric("orders", 1, { gateway: "pix" }, type: :counter)             # the sum of the calls
Fita.metric("charge.duration", 0.84, type: :histogram, unit: "s")        # for the p95
```

The SDK adds up in the process and sends one point per combination of labels every minute: calling it on every request costs about 6 µs, and no extra network request. Something that changes every time (the order id, the email) cannot be a label: past 500 combinations per metric, the new ones add up in a single series, and the SDK warns on `$stderr`.

Sent automatically, with OpenTelemetry's names:

- **requests:** `http.server.request.duration`, in seconds, by method, route and status, with no need for traces, through `Fita::Rack` (in Rails, the Railtie already adds it). The route is the template (`/orders/:id`), from Rails and Sinatra, and the URL is never sent; in other frameworks, the measurement goes without the route. In a mounted engine, the route comes without the prefix it was mounted on. WebSockets are not measured;
- **the process:** `process.cpu.utilization`, `process.memory.usage`, `process.thread.count`, `ruby.gc.duration` and `ruby.memory.live_objects`. Memory only on Linux: on other systems, the standard library does not report it. In a serverless function (Lambda, Vercel), none of them.

With several processes (Puma in cluster mode), each one adds up its own, even with `preload_app!`: what the parent added up before the fork is sent by the parent. A gauge becomes the average across them. `Fita.flush` sends the app's metrics and the request ones; the process ones go out only every minute and at the end.

Metrics count towards the GB of your plan, 30 bytes per point (a histogram, one point per bucket): the process ones add up to about 7 MB a month per process, and each route in use, up to 20 MB. `Fita.init(metrics: "app")` (or `FITA_METRICS=app`) keeps only the ones from `Fita.metric`, and `"off"` turns them all off.

## Options

Other `Fita.init` options: `env` (in `"development"`, it writes to `$stderr` what it would send, and does not send), `log_level` (`"info"` in production and `"debug"` elsewhere), `sample_rate` (the fraction of requests that become traces), `batch: { interval: 1, max_items: 500, max_bytes: 1_048_576 }` (the default is also the limit), `region` (the key's region applies), `metrics` (`"all"`, `"app"` or `"off"`) and `release`. Without `service`, the name comes from `OTEL_SERVICE_NAME`, from the Rails app or from the `.gemspec`. The `FITA_*` variables win over the code.

No function raises: with the SDK off or Fita down, the app carries on as usual, and flags answer the `fallback`. The SDK's warnings go to `$stderr`, at most once per minute for each topic.

## What never leaves the app

Passwords, tokens, keys, `authorization` and cookies never leave the app: they become `[redacted]` before sending, with no option to release them. Field names are recognized in English and Portuguese (`password`, `senha`). It also works for the part of a log message that came from a field with such a name (`"login #{password}"` with the field `password`). The same goes for an object turned into text (`"login #{body}"`, a `to_json`, an `inspect`): the value of the field disappears, and the rest of the message stays. So does a `Bearer …` or a JWT in the middle of a text, and field names go through the same redaction as values.

Card numbers and Brazilian documents (CPF and CNPJ) also become `[redacted]` by default, and you can adjust that with `redact: { allow: ["cpf"], patterns: false }`.

The full documentation is at https://fita.sh/docs/sdk.
