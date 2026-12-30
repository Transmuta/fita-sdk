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

**Outside Rails** (Sinatra, Hanami, scripts), use `require "fita"` and `Fita.init`; in a Rack app, `use Fita::Rack` in `config.ru` sends the error that escapes the request, and gives each request its own user, fields and steps.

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

- **Logs:** `Fita.debug/info/warn/error(message, fields)`, where an error can take the place of the fields (`Fita.error("payment failed", e)`), plus what the app already writes through `Logger` (including `Rails.logger`), at the level the app configured. The gem does not load `logger`: it hooks into it when the app loads it. With semantic_logger (and rails_semantic_logger), `Fita.init` adds a Fita appender: the payload and the named tags become fields. A line written alone as JSON (lograge, `ougai`, a formatter of your own) becomes the log's message, level and fields. The log keeps going where it went before.
- **Fields for a whole block:** `Fita.with_fields(order: order.id) { ... }` puts them in every log and error inside.
- **Errors:** `Fita.capture_error(e)`, or without an argument inside a `rescue`. The cause (`e.cause`) goes along, and so do the errors inside one that gathers several, and what the driver says of the error: `error.code` (Postgres's `23505`, `ECONNREFUSED`), `error.table`, `error.constraint`… Never what holds a row's values (Postgres's detail, the SQL). The error of a request carries its last 50 steps (the logs and the outgoing calls of `Net::HTTP`), its method and its route's template, never the address. Unhandled errors are sent automatically, and the process ends as it would without the SDK. In Rails, what Rails handles and reports (`Rails.error`, the 500 page) is also sent. The same error is sent only once, wherever it comes from.
- **Jobs:** an ActiveJob job (on GoodJob, Solid Queue, Sidekiq, Resque…) or a Sidekiq job that fails becomes an error, with the job's name. What the job handles (`retry_on`, `discard_on`) belongs to the app, and a `perform_now` called by the app returns the error to the app. With traces, a job continues the trace of the request that queued it. A worker that forks per job (Resque) waits for the data to be sent at the end of each job, before `exit!`.
- **Flags:** `Fita.flag(name, fallback)` and `Fita.variant(name, fallback)` answer right away, with the rules in memory. To wait for the rules at startup, `Fita.ready(5)`. `Fita.get_all_flags` gives every flag; `Fita.get_browser_flags`, only the ones Fita marks for the browser, to start the page with: `<script>window.flags = <%= raw Fita.to_html_json(Fita.get_browser_flags) %></script>`.
- **Heartbeats:** `Fita.with_heartbeat("backup") { ... }` tells the heartbeat in Monitors that the job ran or failed, and how long it took; `Fita.heartbeat("backup")` only says it ran. Turn on the project-key option in the heartbeat.
- **Analytics:** `Fita.track(event, properties)` and `Fita.identify(id, email: ..., company: ..., properties: { plan: "pro" })`. The properties decide flags and stay in the app, except the ones named in `keep_properties: ["plan"]`.
- **Metrics:** `Fita.metric(name, value, labels)`, plus the request and process metrics, which are automatic (see below).
- **The user:** inside the block of `Fita.with_user(id) { ... }`, logs, errors, events and flags carry the user, and so do the threads and fibers created inside it, until the block ends (a thread the block returns keeps it to its own end). Without an id (nobody signed in), the block just runs. What decides flags goes along: `Fita.with_user(user.id, email: user.email, properties: { plan: user.plan })`. In a request, the logged-in user is picked up automatically (the `current_user` of Devise and Warden, the `Current.user` of Rails 8), only the id and only when the app has already loaded it: the SDK does not query the database. A `with_user` in the code wins, and `Fita.init(capture_user: false)` turns this off.
- **Traces:** with the `fita-sh-tracing` gem, each request and each job become a trace, with their logs, errors and flags. `Fita.span("load the cart") { ... }` adds a span; without the gem, it just runs the block.
- **AWS Lambda:** the process freezes between calls, so wrap the handler: `HANDLER = Fita::Lambda.wrap_handler { |event:, context:| charge(event) }`, with `def handler(event:, context:) = HANDLER.call(event: event, context: context)`. It waits up to 2 s for what the invocation sent.
- **Puma, Unicorn and other servers that fork:** after the fork, the child brings the queue, the metrics and the threads up to date by itself, with no configuration.
- **The end:** at the end of the process and on `SIGTERM`, the SDK waits up to 2 s for what is left to be sent. In a script, `Fita.flush` or `Fita.close` at the end makes sure everything goes out. Timeouts are in seconds.

A block's result is given back as it is. **An `ActiveRecord::Relation` is a query not run yet**, and the SDK does not run it for you: inside `span` and `with_heartbeat`, end the block with `.load` or `.to_a`, or the query runs later, outside the measurement, and its failure says `ok`. Threads and `Concurrent::Promises` futures are followed to the end.

## Metrics

```ruby
Fita.metric("queue.emails", queue.size)                                  # the last value of the minute
Fita.metric("orders", 1, { gateway: "pix" }, type: :counter)             # the sum of the calls
Fita.metric("charge.duration", 0.84, type: :histogram, unit: "s")        # for the p95
```

The SDK adds up in the process and sends one point per combination of labels every minute: calling it on every request costs about 6 µs, and no extra network request. Something that changes every time (the order id, the email) cannot be a label: past 500 combinations per metric, the new ones add up in a single series, and the SDK warns on `$stderr`.

Sent automatically, with OpenTelemetry's names:

- **requests:** `http.server.request.duration`, in seconds, by method, route and status, with no need for traces, through `Fita::Rack` (in Rails, the Railtie already adds it). The route is the template (`/orders/:id`), from Rails and Sinatra, and the URL is never sent. Health probes, the metrics scrape and static files are left out (see `ignore_paths`); in other frameworks, the measurement goes without the route. In a mounted engine, the route comes without the prefix it was mounted on. WebSockets are not measured;
- **the process:** `process.cpu.utilization`, `process.memory.usage`, `process.thread.count`, `ruby.gc.duration` and `ruby.memory.live_objects`. Memory only on Linux: on other systems, the standard library does not report it. In a serverless function (Lambda, Vercel), none of them.

With several processes (Puma in cluster mode), each one adds up its own, even with `preload_app!`: what the parent added up before the fork is sent by the parent. A gauge becomes the average across them. `Fita.flush` sends the app's metrics and the request ones; the process ones go out only every minute and at the end.

Metrics count towards the GB of your plan, 30 bytes per point (a histogram, one point per bucket): the process ones add up to about 7 MB a month per process, and each route in use, up to 20 MB. `Fita.init(metrics: "app")` (or `FITA_METRICS=app`) keeps only the ones from `Fita.metric`, and `"off"` turns them all off.

## Options

`Fita.init` takes these, and the `FITA_*` variable, where there is one, wins over the code (`ignore_paths` adds up):

- `release` (`FITA_RELEASE`): the deploy's version, so Fita can tell which deploy an error started in. Without it, the commit the deploy platform reports (Render, Railway, Heroku, GitHub Actions, GitLab CI); with none, the SDK warns once. Kubernetes reports none: put it in the image (`ENV FITA_RELEASE=$GIT_SHA`) or in the pod's env.
- `service` (`FITA_SERVICE`): without it, `OTEL_SERVICE_NAME`, the Rails app's name or the `.gemspec`'s.
- `env` (`FITA_ENV`): in `"development"`, it writes to `$stderr` what it would send, and does not send.
- `log_level` (`FITA_LOG_LEVEL`): `"info"` in production and `"debug"` elsewhere.
- `sample_rate` (`FITA_SAMPLE_RATE`): the fraction of requests that become traces; one with an error always goes whole.
- `trace_propagation_targets` (`FITA_TRACE_PROPAGATION_TARGETS`): which addresses get the `traceparent` in outgoing calls: `["api.example.com", "*.internal.example", "https://example.com/v2", /regex/]`, or `["*"]`. **None by default.**
- `ignore_paths` (`FITA_IGNORE_PATHS`): more paths that become neither a trace nor a request metric, besides `/health`, `/healthz`, `/ready`, `/readyz`, `/livez` and `/metrics`. **Rails' own health check is `/up`: add it**, `ignore_paths: ["/up"]`. `trace_routine: true` (`FITA_TRACE_ROUTINE`) keeps them all.
- `ignore_static_assets` (`FITA_IGNORE_STATIC_ASSETS`): `false` keeps a GET to a static file (a script, a style, an image), which is left out the same way.
- `burst`: at most 10,000 logs per 5 s, with warnings and errors counted apart; a log says how many were dropped. `{ max: 1000, period: 1 }` changes it, `false` turns it off.
- `ignore_errors`: errors never sent, by a text in the message or in `Type: message`, or by a regular expression: `["ECONNRESET", /\AAbortError:/]`.
- `breadcrumbs`: `false` stops sending the steps; `{ full_paths: true }` keeps the whole path of each URL, with what can be a secret in it.
- `flags_interval`: seconds between fetches of the flag rules, 30 by default, from 1 to 3600.
- `batch`: `{ interval: 1, max_items: 500, max_bytes: 1_048_576 }`; the maximums can only be lowered.
- `metrics` (`FITA_METRICS`): `"all"`, `"app"` or `"off"`.
- `region` (`FITA_REGION`): the key's applies; this only checks it.
- `enabled: false` (`FITA_ENABLED=false`) turns everything off.

No function raises: with the SDK off or Fita down, the app carries on as usual, and flags answer the `fallback`. The SDK's warnings go to `$stderr`, at most once per minute for each topic.

## What never leaves the app

Passwords, tokens, keys, `authorization` and cookies become `[redacted]` before sending. Field names are recognized in English and Portuguese (`password`, `senha`). It also works for the part of a log message that came from a field with such a name (`"login #{password}"` with the field `password`). The same goes for an object turned into text (`"login #{body}"`, a `to_json`, an `inspect`): the value of the field disappears, and the rest of the message stays. So does a `Bearer …` or a JWT in the middle of a text, and field names go through the same redaction as values.

What a database driver or an ORM writes in a text loses its values too, and no option lets them through: the password of a connection address, the row a database quotes in its error, and the query an ORM logs in debug (Rails, Sequel), which keeps its shape. The command the `mongo` gem logs goes whole. Some values can't be told from the rest, and are sent: one written with no quotes in a query (`where name = ana`), the ones of a `select` with no table after a bracket (`[db] select 'ana'`), one between double quotes when nothing says that the database is MySQL and the table's name is not between backticks, a comment in the query (Rails' `query_log_tags`), the names of the fields of a MongoDB document, and what your own code writes in an error or a log. The same goes for some secrets in the middle of a text: a provider's key with no name beside it (`sk_live_…`), what comes after `Basic`, one after its name and a space when it has fewer than 16 characters or only letters or only digits (`token: abc123`), `(code=…`, a token the text cut in half, and the password of an address with an `@` and then a `/` in it that were not encoded, or that starts with a number and a `/`. In the query of a span, a name you add in `redact` hides its field, but a secret written there with no quotes may lose only its numbers.

Card numbers and Brazilian documents (CPF and CNPJ) also become `[redacted]` by default. `redact: { fields: ["enrollment"], allow: ["token_count"], patterns: false }` hides more names, lets an exact name through and turns the search inside texts off. **`allow` lets any name through, a password's included**, with a warning; a `Bearer …` or a JWT never goes. `true`, `false` and a count of tokens (`has_password: true`, `prompt_tokens: 812`) are not secrets, and go.

The full documentation is at https://fita.sh/docs/sdk.
