# fita-sh/fita

The [Fita](https://fita.sh) SDK for PHP: logs, errors, metrics, Analytics and Flags, in a package with no dependencies. PHP 8.2 or newer, with no required extension beyond the ones that ship with every PHP.

```sh
composer require fita-sh/fita:~0.1.0        # and fita-sh/fita-tracing:~0.1.0, for traces
```

```php
use FitaSh\Fita;

Fita::init(['service' => 'checkout']); // the secret key comes from FITA_KEY

Fita::withUser($user->id, function () use ($order) {
    if (Fita::flag('free-shipping', false)) {
        applyFreeShipping($order);
    }
    try {
        charge($order);
        Fita::info('charged', ['order' => $order->id]);
    } catch (GatewayError $err) {
        Fita::captureError($err, ['order' => $order->id]);
        http_response_code(502);
    }
});
```

- **Logs:** `Fita::debug/info/warn/error($message, $fields)`, or with an error in place of the fields (`Fita::error('payment failed', $err)`), which goes with its stack and its cause, plus the warnings PHP itself already raises (`trigger_error`, `E_WARNING`, `E_NOTICE`, at the app's `error_reporting` level). On Laravel and Symfony, Monolog is wired up automatically; on Slim and anything else, it takes one line: `$logger->pushHandler(new FitaSh\Monolog\Handler());`. If you log through a `Psr\Log\LoggerInterface`, use `new FitaSh\Psr3Logger('channel')`. A message built from a template (`'login {password}'`, Monolog's `PsrLogMessageProcessor`) never carries the value of a field that must not leave the app: that part becomes `[redacted]`, just like the field. A line the app writes alone as JSON, with a `message` or `msg` (`{"message":"order paid","severity":"warning","order":88231}`), becomes that message, with its level and the rest as fields you can filter on.
- **Errors:** `Fita::captureError($err)`; unhandled errors and fatal errors are sent automatically, and the process ends the way it would without the SDK (same exit code, 255 on the command line). If the app has its own handler (`set_exception_handler`), that handler decides. Each error is sent only once, with what caused it (`getPrevious()`). The code and the names a database driver gives go as fields (`error.sqlState: 23505`, `error.constraint`, `error.table`); a row's values don't, not even from the message: PDO writes them there (`Key (email)=(ana@example.com) already exists`), and so does Laravel's `QueryException`, with the SQL. The message arrives with the SQL and its `?` (after `Query:`), and without the values.
- **Flags:** `Fita::flag($name, $fallback)` and `Fita::variant($name, $fallback)` answer right away, from the rules in memory. To wait for the rules at startup, use `Fita::ready(5)`. `Fita::getBrowserFlags()` gives the flags Fita marks for the browser, decided for the request's user, in the shape `@fita-sh/browser`'s `bootstrap` takes, so the page's first paint has the right variant. Write it in the page with `toHtmlJson`, which escapes what could close the `<script>`: `<script>window.FITA_FLAGS = <?= Fita::toHtmlJson(Fita::getBrowserFlags()) ?></script>` (in Blade, `{!! !!}`). `Fita::getAllFlags()` gives every flag, for the server's own use: never put it in the page. An exposure goes once a day per flag, user and variant; for a rule by cohort, only once Fita has said the user's cohorts.
- **Analytics:** `Fita::track($event, $properties)` and `Fita::identify($id, ['email' => ..., 'company' => ...])`.
- **What the app knows about the user**, for the flag rules by property: `Fita::withUser($id, $fn, ['properties' => ['plan' => 'pro']])`, for the request, or `properties` in `identify`. They only decide flags. To also see one on the person's page in Fita, name it in `'keep_properties' => ['plan']`. The device, for the rules by device, comes from the request's `User-Agent`. With nobody signed in, `Fita::withUser($user?->id, $fn)` runs `$fn` with no user.
- **The request's context:** `Fita::withFields(['tenant' => 'acme'], $fn)` puts fields on every log and error inside; nested ones add up, and a log's own fields win. The last 50 steps of the request (its logs, and its calls through `Http::` or the Guzzle middleware, with the method, the URL without the query and the status) go with its error as breadcrumbs. The URL's path goes without what can be a secret (a webhook's path, a token, an e-mail, an id). `'breadcrumbs' => false` turns them off.
- **Spans of your own:** `Fita::span('charge', fn () => charge($order), ['order.id' => $order->id])` times a block inside the request's trace, with `fita-sh/fita-tracing`; without it, it only runs the function. It returns what the function returns and lets its error through. A Guzzle promise is followed until it settles.
- **Heartbeats:** `Fita::heartbeat('backup-nightly')` says a job ran (`'error'` as the second argument, that it failed), and `Fita::withHeartbeat('backup-nightly', $job)` runs it and says how it went, with the duration. The heartbeat with that slug in Monitors has to accept the Sentry check-in (an option in it, off by default).
- **Metrics:** `Fita::metric($name, $value, $labels)`, plus the request duration, which is automatic (see below).
- **Traces:** with `fita-sh/fita-tracing`, each request becomes a trace, with its logs, errors and flags. `'sample_rate' => 0.1` sends 10% of requests; a request with an error is always sent in full.
- **Queues, workers and Octane:** call `Fita::flush()` at the end of each job or request, or `Fita::close()` at the end of the script. Timeouts are in seconds.

## Metrics

```php
Fita::metric('queue.emails', $queue->count());                      // the last value of the minute
Fita::metric('orders', 1, ['gateway' => 'pix'], 'counter');         // the sum of the calls
Fita::metric('charge.duration', 0.84, [], 'histogram', 's');        // for p95
```

One point is sent per label combination every minute, not one per call or per request. Anything that changes on every call (the order id, the email) cannot be a label: past 500 combinations per metric, new ones are added up in a single series, and the SDK warns in the PHP error log.

The request duration is sent automatically, under its OpenTelemetry name: `http.server.request.duration`, in seconds, by method, route and status, with no need for traces. On Laravel and Symfony the route is the template (`/orders/{id}`), and the actual URL is never sent; on a page without a framework, or on Slim, the measurement has no route. Process metrics (memory, CPU) do not exist here: the process belongs to the request.

**On PHP-FPM**, the process is done when the request ends, so the totals of the minute live in the SDK's directory: each request appends a line to a file (about 0.2 ms, with a lock), and the one that finds the minute complete sends the totals, after the response. If the site goes quiet, the last period goes out on the next request or the next command of the app (the scheduler), with the correct time. Calling `Fita::flush()` on a page does not send them any sooner. Without the directory (`'cache_dir' => false`, or no write permission), metrics from pages are not sent. In a long-running process (a queue, Octane), the totals stay in that process's memory.

Metrics count toward your plan's GB, at 30 bytes per point (for a histogram, one point per bucket): each route in use adds up to 20 MB per month per machine, not per process. `'metrics' => 'app'` (or `FITA_METRICS=app`) keeps only the ones from `Fita::metric`, and `'off'` turns them all off.

## Laravel

On Laravel the package registers itself (through package discovery): all you need is `FITA_KEY` in `.env`. It joins the log channel stack (`LOG_STACK` gains `fita`), so `Log::` keeps writing to the file too. Errors arrive through Laravel's exception handler (with the same `dontReport` filter), only once even if the app also calls `Fita::captureError`, and an error in a job is sent from inside the job, also only once. The error carries the method and the route's template (`/orders/{id}`), never the address. The authenticated user (id only) is attached to the logs, errors and flags for the rest of the request. Whatever was collected is sent at the end of the request (`terminating`) and, on Octane, queues and the scheduler, after each request, task or job, and each of them starts with nothing of the previous one (user, fields, steps). With `fita-sh/fita-tracing` installed, traces turn on automatically too (see its README). To change the defaults, run `php artisan vendor:publish --tag=fita-config`. The package does not depend on Laravel or Monolog: this part is only loaded by them. Laravel 12 and 13.

## Symfony

A bundle, with no Flex recipe: register it and set `FITA_KEY` in `.env`.

```php
// config/bundles.php
FitaSh\Symfony\FitaBundle::class => ['all' => true],
```

The bundle starts the SDK when the kernel boots and adds the `fita` handler to the Monolog config (all channels), without taking logs away from where they already go. An error that reaches `kernel.exception` unhandled is sent only once (404s and other 4xx from `HttpException` are not), and so are errors from commands and from Messenger. The authenticated user is sent through the user's `getId()`, never through the Symfony identifier, which is usually the email. Data is sent on `kernel.terminate`, after the response. With `fita-sh/fita-tracing` installed, the request becomes a trace, and a Messenger message continues the trace of whoever sent it. The calls of Symfony's HttpClient are not steps of the error nor spans, and don't carry the `traceparent`. Configuration is optional, in `config/packages/fita.yaml` (`service`, `env`, `sample_rate`, `metrics`, `redact`, `user: false`, `monolog: false`, `trace_propagation_targets`…); without `env`, Symfony's `prod` becomes `production` and `dev` becomes `development`. The package does not depend on Symfony: this part is only loaded by it. Symfony 6.4, 7 and 8.

## Slim and everything else

Call `FitaSh\Fita::init([...])` in your `bootstrap` and, if the app uses Monolog, `$logger->pushHandler(new FitaSh\Monolog\Handler());` where it builds the logger. Monolog 3.

## Configuration

Everything has a default, and the environment variable wins over the code (`FITA_KEY`, `FITA_SERVICE`, `FITA_ENV`, `FITA_RELEASE`, `FITA_LOG_LEVEL`, `FITA_SAMPLE_RATE`, `FITA_TRACE_PROPAGATION_TARGETS`, `FITA_METRICS`, `FITA_IGNORE_PATHS`, `FITA_TRACE_ROUTINE`, `FITA_IGNORE_STATIC_ASSETS`, `FITA_REGION`, `FITA_HOST`, `FITA_ENABLED`).

- `release`: the deploy's version, so Fita can tell which deploy an error started in. Without it, `FITA_RELEASE` or the commit the deploy platform reports; with none, the SDK warns in the PHP error log and sends no version;
- `service`: without it, `OTEL_SERVICE_NAME`, then the name in the app's `composer.json` (`acme/checkout` becomes `checkout`), and only then `php`;
- `env`: `production` by default; in `development`, the SDK writes what it would send to the PHP error log, and sends nothing;
- `log_level`: `info` in `production` and `debug` elsewhere; an unknown level triggers a warning and the default is kept;
- `region` (`br`, `us`, `de`): the key already says the region, and the key's region is the one used (if the two disagree, the SDK warns); without `host`, data goes to `https://in-<region>.fita.sh`;
- `batch`: `['interval' => 1.0, 'max_items' => 500, 'max_bytes' => 1048576]` is both the default and the cap; the interval must be between 0.1 s and 60 s, and anything beyond a limit is set to that limit, with a warning;
- `sample_rate`: the fraction of requests that become traces (with `fita-sh/fita-tracing`);
- `metrics`: `all` (the default), `app` (only the ones from `Fita::metric`) or `off`;
- `trace_propagation_targets`: who gets the `traceparent` in outgoing calls (with `fita-sh/fita-tracing`), or `['*']` for all; none by default;
- `flags_interval`: how often the flag rules are refreshed, in seconds: 30 by default, from 1 to 3600;
- `burst`: at most 10,000 logs per 5 s by default, so a loop that logs without stopping doesn't spend the plan's GB. Warnings and errors count apart. The ones over it are dropped, and a warn log (`fita.dropped`) says how many. `['max' => 1000, 'period' => 5]` changes it, and `false` turns it off. The count is per process: on PHP-FPM, per request;
- `ignore_paths`: more paths whose requests become neither a trace nor a point of the request duration (`['/saude']`, or `FITA_IGNORE_PATHS=/saude,/ping`). The health probes and the metrics scrape (`/health`, `/healthz`, `/ready`, `/readyz`, `/livez`, `/metrics`) always are, unless `trace_routine` is `true`;
- `ignore_static_assets`: a GET to a static file that PHP answers becomes neither one; `false` keeps them;
- `ignore_errors`: errors never sent: a text that appears in the message or in `Type: message`, or `['regex' => '#^AbortError:#']`;
- `breadcrumbs`: `false` stops sending the request's last steps with its error; `['full_paths' => true]` keeps the whole path of each URL in them and in the span of an outgoing call;
- `keep_properties`: the user's properties that `identify` sends for Fita to keep; none by default;
- `redact`, `before_send`, `host`, `enabled`, `cache_dir` and `finish_request`: see https://fita.sh/docs/sdk.

## One request per process

PHP-FPM and mod_php live one request at a time, with no background thread, and the SDK was built for that:

- **Nothing is sent in the middle of the request.** Everything waits for its end, and goes out after the response has been delivered (`fastcgi_finish_request` on FPM, `litespeed_finish_request` on LiteSpeed), with a 2 s timeout. Whoever asked for the page does not wait for Fita. On mod_php and `php -S`, which have no way to deliver the response first, the timeout is the same. The `'finish_request' => false` option leaves the response to the app. With the `curl` extension, the queues (logs, errors, events, traces and metrics) are sent in parallel, so sending takes as long as the slowest request, not the sum of them all; without it, over PHP streams, they are sent one after another.
- **One request at a time talks to Fita.** Each one writes what it collected to a file in the SDK's directory, which does not depend on the network, and only the one that gets the turn sends, both its own data and that of the others. With Fita slow or down, at most one process of the site waits for it: measured with 16 PHP-FPM processes, throughput matches the site without the SDK whether the connection is refused, Fita is silent, slow or answering 500, or DNS is stuck. After a failure, nobody tries again until the next scheduled time (1 s, 2 s, 4 s… up to 5 min, or the `Retry-After`), and that is a single attempt, with 0.5 s to open the connection and the same 2 s timeout overall.
- **Flag rules are kept from one request to the next**, in APCu if it is enabled, or in a file in a directory that belongs only to the process's user (`fita-sh-<uid>` in the temporary directory, permission 0700, files 0600, written atomically). One request at a time, every 30 s, refreshes the rules at its end, using the `ETag`; the others use the stored ones. Flag exposures and SDK warnings are also counted across requests, so they do not repeat.
- **Whatever is not sent in time is stored** in that same directory (up to 10 MB, already redacted), and the end of a later request sends it. When it is full, the oldest logs and traces are dropped first, and errors last. A process that dies in the middle of sending takes nothing down with it.
- **The metrics totals** of the minute live in that directory too (see **Metrics** above).
- **On the command line** (scripts, queues, Laravel Octane, RoadRunner, FrankenPHP in worker mode), a batch that is ready goes out on the first SDK call after 1 s, 500 items or 1 MB, and the rules are refreshed on the first call after 30 s, always with a short timeout. In a worker that serves requests, call `Fita::flush()` after delivering each response (on Laravel Octane and Laravel queues, the package already does it). When the process ends and on `SIGTERM` (with the `pcntl` and `posix` extensions, and if the app has no handler of its own), the SDK waits up to 2 s for data to be sent, and the process ends the way it would without it.

Change the directory with `'cache_dir' => '/path'`. With `false`, the SDK uses no files at all, and each request sends its own data: without APCu to let one request warn the others, each one waits up to 0.5 s when Fita is silent. On a site with traffic, leave the directory on.

## Versions

PHP 8.2 or newer: 8.1 left security support at the end of 2025, 8.2 is supported until the end of 2026 and is the PHP in Debian 12, and OpenTelemetry for PHP already requires 8.2. CI tests 8.2 through 8.6. No extension is required beyond the ones that ship with every PHP (`json`, `pcre`, `hash`); either `openssl` (for HTTPS over streams) or `curl` has to be there, and `zlib` (to compress requests), `apcu`, `pcntl` and `posix` are used when available.

## Security

Passwords, tokens, keys, `authorization` and cookies become `[redacted]` before sending. What can't be a secret stays: `hasPassword: true`, and a count of tokens (`prompt_tokens: 812`). To let another field through, name it exactly in `'redact' => ['allow' => ['token_count']]`: its value then goes out in the clear, and the SDK warns when the name is a credential's. A `Bearer …` or a JWT in the middle of a text is hidden even then, and so is a field of an object that was turned into text (`json_encode`, `print_r`, `var_export`): the value is removed, and the rest of the message stays. Field names go through the same redaction as values. CPF, CNPJ (Brazilian tax ids) and card numbers also become `[redacted]` by default, and `'patterns' => false` turns off the search by format. An error's stack carries file, line and function, never argument values or source code. The key is only sent in the header, only over HTTPS (HTTP only to the local machine), through curl when available or PHP streams otherwise, with the certificate verified in both; redirects are not followed. It also does not show up in a `var_dump` of the client, in a `serialize` or in the arguments of an error's backtrace.

What a database driver or an ORM writes in a text loses its values too, and no option lets them through: the password of a connection address (`postgres://shop:password@db/shop`), the row a database quotes in its error (`Key (email)=(…)`), and the queries an app logs (Laravel's `DB::listen` and `DB::getQueryLog()`, Doctrine's logging middleware) or MongoDB's driver does, which keep their shape. Some values can't be told from the rest, and are sent: one written with no quotes in a query (`where name = ana`), one between double quotes when nothing says that the database is MySQL, the named bindings of a query when they are the log's own fields (`Log::debug($query->sql, ['name' => 'ana'])`: put them in `bindings`), what comes after a line break inside a binding that Monolog wrote in a text, a `select` with no table after a bracket (`[db] select 'ana', 41`), the names of the fields of a MongoDB document, and what your own code writes in an error or a log.

Some secrets can't be told from the rest either, and are sent: a token known only by its look (`sk_live_…`, `ghp_…`) with no secret name before it, `Basic …` in the middle of a text, one after a space with fewer than 16 characters or without a letter or a digit in it (`password: hunter2x9`), the one in `(code=…`, a token that was cut, and the rest of an address password that starts with a number and a `/`, or has an `@` and then a `/`, without being encoded. Inside the query of a span, a name you added in `'redact'` may lose only the numbers of its value.

Full documentation is at https://fita.sh/docs/sdk. Security issues: https://github.com/Transmuta/fita-sdk/security.
