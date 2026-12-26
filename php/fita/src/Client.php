<?php

declare(strict_types=1);

namespace FitaSh;

use FitaSh\Internal\Address;
use FitaSh\Internal\Alerts;
use FitaSh\Internal\Api;
use FitaSh\Internal\Bridge;
use FitaSh\Internal\ClientSink;
use FitaSh\Internal\Clock;
use FitaSh\Internal\Core;
use FitaSh\Internal\Device;
use FitaSh\Internal\Env;
use FitaSh\Internal\Errors;
use FitaSh\Internal\Guard;
use FitaSh\Internal\HtmlJson;
use FitaSh\Internal\Http;
use FitaSh\Internal\Person;
use FitaSh\Internal\Promises;
use FitaSh\Internal\Recorder;
use FitaSh\Internal\Redact;
use FitaSh\Internal\Routine;
use FitaSh\Internal\Scopes;
use FitaSh\Internal\Settings;
use FitaSh\Internal\SettingsReader;
use FitaSh\Internal\Text;
use FitaSh\Internal\TracingBridge;
use FitaSh\Internal\UserScope;

/**
 * The Fita SDK for PHP (https://fita.sh/docs/sdk): logs, errors, metrics, Analytics, Flags and the user
 * of the request, following contract 1. The `Fita` class exposes the functions of a single client; tests
 * create their own.
 *
 * The rules that hold for everything here:
 *
 * - **it never takes the app down.** Every public call swallows its own errors, and an internal error
 *   becomes a warning in the PHP error log (`error_log`), at most once a minute for each subject.
 *   With Fita down, the app carries on as usual, and flags answer with the `fallback` or the last stored
 *   rule;
 * - **nothing is sent without redaction**, which runs after `before_send`: not even the app's own code
 *   can send a password by accident;
 * - **the key only travels over HTTPS** and in the header, never in the URL;
 * - **it does not hold the response.** PHP has no background thread: on the web, everything waits for the
 *   end of the request, and goes out after the response has been delivered (`fastcgi_finish_request`), with
 *   a 2 s timeout. On the command line, a batch that is ready goes out on the first call after 1 s, and at the end
 *   of the process, also with a 2 s timeout.
 *
 * The public calls live here, and each one just goes through `Guard` and hands the work to the part that
 * does it. `Internal\Core` puts the parts together and describes the path of an item to Fita.
 */
final class Client
{
    public const VERSION = '0.1.0';
    public const USER_AGENT = 'fita-sh-php/' . self::VERSION;

    private readonly Http $http;
    private readonly Clock $clock;
    private readonly Alerts $alerts;
    private readonly Guard $guard;
    private readonly Scopes $scopes;

    /** @var 'web'|'cli' */
    private readonly string $mode;

    /** The running SDK; `null` until an `init` succeeds. It stays here after `close` (see `core`). */
    private ?Core $core = null;
    private bool $closed = false;

    /** `init` was called, even if it left the SDK off: from there on, silence is what the app chose or was warned about. */
    private bool $asked = false;

    /**
     * @param array{writer?: callable(string): void, http?: Http, now?: callable(): float, sleep?: callable(float): void, mode?: 'web'|'cli'} $internals
     *        what the tests replace; the app passes nothing
     */
    public function __construct(array $internals = [])
    {
        $this->http = $internals['http'] ?? new Http();
        $this->clock = new Clock($internals['now'] ?? null, $internals['sleep'] ?? null);
        $this->alerts = new Alerts($this->clock, $internals['writer'] ?? null);
        $this->guard = new Guard($this->alerts);
        $this->scopes = new Scopes();
        $this->mode = $internals['mode'] ?? (in_array(PHP_SAPI, ['cli', 'phpdbg', 'embed'], true) ? 'cli' : 'web');
    }

    /**
     * The parts of the SDK, while it is running: before `init` and after `close`, no call sends anything.
     * Only flags keep answering after that, with the last rules.
     */
    private function core(): ?Core
    {
        return $this->closed ? null : $this->core;
    }

    /** The same, for a public call: one before `init` warns, once, because what it gave Fita is lost. */
    private function on(string $what): ?Core
    {
        if (!$this->asked && !$this->closed) {
            $this->asked = true;
            if (strtolower(Env::get('FITA_ENABLED') ?? '') !== 'false') {
                $this->alerts->alert('early', 'Fita::' . $what . ' was used before Fita::init: until it runs, nothing is sent and flags answer the fallback. Call Fita::init first, when the app starts.');
            }
        }

        return $this->core();
    }

    /**
     * Starts the SDK. The environment variables (`FITA_KEY`, `FITA_HOST`, `FITA_SERVICE`, `FITA_ENV`,
     * `FITA_RELEASE`, `FITA_LOG_LEVEL`, `FITA_METRICS`, `FITA_ENABLED`) win over the code.
     *
     * @param array<string, mixed> $options
     */
    public function init(#[\SensitiveParameter] array $options = []): void
    {
        $this->guard->run('init', null, fn () => $this->start($options));
    }

    /** @param array<string, mixed> $options */
    private function start(#[\SensitiveParameter] array $options): void
    {
        if ($this->core !== null || $this->closed) {
            $this->alerts->alert('init:twice', 'Fita::init was called again; the first configuration stays in effect.');

            return;
        }
        $this->asked = true;
        $settings = (new SettingsReader($this->alerts, $this->http))->read($options);
        if ($settings === null) {
            return;
        }
        $this->core = new Core($settings, $this->http, $this->clock, $this->alerts, $this->guard, $this->scopes, $this->mode);
        Bridge::$sink = new ClientSink($this);
        if ($this->mode === 'web') {
            // the process is the request
            $this->scopes->beginWork(Device::of($_SERVER['HTTP_USER_AGENT'] ?? null), null, self::method($_SERVER['REQUEST_METHOD'] ?? null));
        }
        $this->core->hooks->install($settings, $this->mode, $this->core->recorder, $this->core->flusher);
    }

    /**
     * A debug log: in `production`, it is only sent when `log_level` is `debug`.
     *
     * @param array<array-key, mixed>|\Throwable $fields
     */
    public function debug(string|\Stringable $message, array|\Throwable $fields = []): void
    {
        $this->guard->run('debug', null, fn () => $this->on('debug')?->recorder->log('debug', (string) $message, self::fields($fields)));
    }

    /**
     * A log of something that happened.
     *
     * @param array<array-key, mixed>|\Throwable $fields
     */
    public function info(string|\Stringable $message, array|\Throwable $fields = []): void
    {
        $this->guard->run('info', null, fn () => $this->on('info')?->recorder->log('info', (string) $message, self::fields($fields)));
    }

    /**
     * A log of something that deserves attention but did not break.
     *
     * @param array<array-key, mixed>|\Throwable $fields
     */
    public function warn(string|\Stringable $message, array|\Throwable $fields = []): void
    {
        $this->guard->run('warn', null, fn () => $this->on('warn')?->recorder->log('warn', (string) $message, self::fields($fields)));
    }

    /**
     * An error log. For an error grouped in Fita's Errors, use `captureError`; an error in place of the fields
     * (`Fita::error('payment failed', $e)`) goes in the log's `error`, with its stack and its cause.
     *
     * @param array<array-key, mixed>|\Throwable $fields
     */
    public function error(string|\Stringable $message, array|\Throwable $fields = []): void
    {
        $this->guard->run('error', null, fn () => $this->on('error')?->recorder->log('error', (string) $message, self::fields($fields)));
    }

    /**
     * The fields of a log: an error in their place goes in `error`.
     *
     * @param array<array-key, mixed>|\Throwable $fields
     * @return array<array-key, mixed>
     */
    private static function fields(array|\Throwable $fields): array
    {
        return $fields instanceof \Throwable ? ['error' => $fields] : $fields;
    }

    /**
     * A log with the given level and origin (the `logger`): this is what the PSR-3 adapter uses. An unknown
     * level becomes `info`, and a message that is a whole JSON object becomes its own message, level and fields.
     *
     * @param array<array-key, mixed> $fields
     */
    public function logAs(string $level, string|\Stringable $message, array $fields = [], ?string $origin = null): void
    {
        $level = isset(Settings::LEVELS[$level]) ? $level : 'info';
        $this->guard->run('log', null, fn () => $this->on('info')?->recorder->line($level, (string) $message, $fields, $origin));
    }

    /**
     * Sends an error. Returns the event id (the same one Fita shows), or `null` for one that is not sent.
     *
     * @param array<array-key, mixed> $fields
     */
    public function captureError(mixed $error, array $fields = []): ?string
    {
        return $this->guard->run('captureError', null, fn () => $this->on('captureError')?->recorder->capture($error, $fields, true));
    }

    /**
     * Sends an error that a framework's exception handler received (Laravel's `reportable`), marked as not
     * handled by the app. An error the app already sent with `captureError` is not sent again.
     *
     * @internal for the framework integrations
     */
    public function captureUnhandled(\Throwable $error, string $mechanism): ?string
    {
        return $this->guard->run('captureUnhandled', null, fn () => $this->core()?->recorder->capture($error, [], false, $mechanism));
    }

    /**
     * Says who the user is: `email`, `name` and `company`, and the `properties` and `device` that flag rules read.
     * Inside `withUser` for the same user, all of it also counts for the flags. The name stays in the app, and of the
     * properties only the ones in `keep_properties` are sent.
     *
     * @param array{email?: string, name?: string, company?: string, properties?: array<string, string|int|float|bool>, device?: string} $traits
     */
    public function identify(string|int|null $id, array $traits = []): void
    {
        $this->guard->run('identify', null, function () use ($id, $traits): void {
            $core = $this->on('identify');
            $person = Person::id($id);
            if ($person === '') {
                $this->alerts->alert('identify', 'identify needs the user\'s id: nothing was sent.');

                return;
            }
            $known = Person::traits($traits);
            $user = $this->scopes->current();
            if ($user?->id === $person) {
                $user->learn($known);
            }
            if ($core !== null) {
                $sent = Person::kept($known, $core->settings->keepProperties);
                $core->recorder->event(['type' => 'identify', 'traits' => (object) $sent] + Recorder::person($person));
            }
        });
    }

    /**
     * A custom event. The `revenue` property, in Brazilian reais, becomes revenue. Inside a request, its page is the
     * route's template (`/orders/{id}`), never the address.
     *
     * @param array<array-key, mixed> $properties
     */
    public function track(string $event, array $properties = []): void
    {
        $this->guard->run('track', null, function () use ($event, $properties): void {
            $core = $this->on('track');
            if ($event === '') {
                return;
            }
            $user = $this->scopes->current();
            $route = $this->scopes->context()?->route;
            $core?->recorder->event(['type' => 'event', 'name' => Text::cut($event, 200), 'properties' => (object) $properties]
                + ($route !== null ? ['path' => $route] : [])
                + ($user !== null ? Recorder::person($user->id) : ['visitor_id' => 'server', 'session_id' => 'server']));
        });
    }

    /**
     * A number from the app: the queue size, the orders placed, how long a charge took. It is added up and
     * sent every minute, one point per label combination: calling it on every request is cheap, but anything
     * that changes on each one (the order id) cannot be a label.
     *
     * `$type`: `gauge` (the default), the last value of the minute; `counter`, the sum of the calls;
     * `histogram`, how the values are distributed, for p95. `$unit`, as in OpenTelemetry: `s`, `ms`,
     * `By` (bytes), `1` (from 0 to 1).
     *
     * Never throws, not even with a wrong type: that is why the arguments have no type in the signature.
     *
     * @param string $name
     * @param int|float $value
     * @param array<string, string|int|float|bool> $labels
     * @param 'gauge'|'counter'|'histogram'|null $type
     * @param string|null $unit
     */
    public function metric(mixed $name, mixed $value, mixed $labels = [], mixed $type = null, mixed $unit = null): void
    {
        $this->guard->run('metric', null, function () use ($name, $value, $labels, $type, $unit): void {
            $core = $this->on('metric');
            $core?->flusher->meter->record($name, $value, $labels, $type, $unit);
            $core?->flusher->tick();
        });
    }

    /**
     * On/off. Answers right away, from the rules in memory; without them, the `fallback`. After `close`, it
     * answers with the last ones.
     */
    public function flag(string $name, bool $fallback): bool
    {
        return $this->guard->run('flag', $fallback, function () use ($name, $fallback): bool {
            $this->on('flag');
            $decision = $this->core?->flusher->flags->decide($name);

            return $decision !== null ? $decision['variant'] === 'on' : $fallback;
        });
    }

    /**
     * The variant (`variants`) or the configuration value (`config`). Without the rules, the `fallback`.
     */
    public function variant(string $name, string $fallback): string
    {
        return $this->guard->run('variant', $fallback, function () use ($name, $fallback): string {
            $this->on('variant');
            $decision = $this->core?->flusher->flags->decide($name);
            if ($decision === null) {
                return $fallback;
            }

            return $decision['kind'] === 'config' ? $decision['value'] : $decision['variant'];
        });
    }

    /**
     * Every flag decided for the current user, by name, without counting an exposure. For the server's own use: for the
     * page, `getBrowserFlags`.
     *
     * @return array<string, array{variant: string, value: string}>
     */
    public function getAllFlags(): array
    {
        return $this->guard->run('getAllFlags', [], function (): array {
            $this->on('getAllFlags');

            return $this->core?->flusher->flags->decideAll(false) ?? [];
        });
    }

    /**
     * The flags the browser may see, for a page made on the server to show the right variant at once: they go to the
     * browser SDK's `bootstrap`, written with `toHtmlJson`. Only the ones Fita marks for the browser.
     *
     * @return array<string, array{variant: string, value: string}>
     */
    public function getBrowserFlags(): array
    {
        return $this->guard->run('getBrowserFlags', [], function (): array {
            $this->on('getBrowserFlags');

            return $this->core?->flusher->flags->decideAll(true) ?? [];
        });
    }

    /**
     * A value as JSON that is safe inside the page's `<script>`: nothing in it can close the tag. An empty array of
     * flags is written as `{}`.
     */
    public function toHtmlJson(mixed $value): string
    {
        return HtmlJson::of($value === [] ? new \stdClass() : $value);
    }

    /**
     * The user for the rest of the request, outside a `withUser` (an inner `withUser` wins). This is what a
     * framework integration uses when the login happens in the middle of the request; `null` removes the
     * user (at the start of a worker's next request).
     *
     * @internal for the framework integrations
     */
    public function setRequestUser(string|int|null $id): void
    {
        $this->guard->run('setRequestUser', null, function () use ($id): void {
            $user = Person::id($id);
            $this->scopes->setRequest($user);
            if ($user !== '') {
                Bridge::tell(static fn (TracingBridge $t) => $t->onUser($user));
            }
        });
    }

    /**
     * Runs `$fn` as the user `$id`: the flags, logs, errors and events inside it carry the user. `$traits` (`email`,
     * `company`, `properties`, `device`) decide the flags, for as long as `$fn` runs, and are not sent. With nobody
     * signed in (`null`), `$fn` runs with no user. Returns whatever `$fn` returns; an error from `$fn` belongs to the
     * app, and reaches it.
     *
     * @template T
     * @param callable(): T $fn
     * @param array{email?: string, name?: string, company?: string, properties?: array<string, string|int|float|bool>, device?: string} $traits
     * @return T
     */
    public function withUser(string|int|null $id, callable $fn, array $traits = []): mixed
    {
        $user = Person::id($id);

        return $user === '' ? $fn() : $this->scopes->run(new UserScope($user, Person::traits($traits)), [], $fn);
    }

    /**
     * Runs `$fn` with `$fields` in every log and error inside it; the call's own fields win, and so do the inner ones.
     * Returns whatever `$fn` returns.
     *
     * @template T
     * @param array<array-key, mixed> $fields
     * @param callable(): T $fn
     * @return T
     */
    public function withFields(array $fields, callable $fn): mixed
    {
        return $this->scopes->run(null, $fields, $fn);
    }

    /**
     * Runs `$fn` inside a span of the current trace, with `fita-sh/fita-tracing`; without it, `$fn` only runs. Returns
     * whatever `$fn` returns, and an error from it marks the span. A promise is followed until it settles.
     *
     * @template T
     * @param callable(): T $fn
     * @param array<string, string|int|float|bool> $attributes
     * @return T
     */
    public function span(string $name, callable $fn, array $attributes = []): mixed
    {
        $tracing = Bridge::$tracing;

        return $tracing === null || $name === '' ? $fn() : $tracing->span(Text::cut($name, 200), $fn, $attributes);
    }

    /**
     * Says that a job ran (`ok`) or failed (`error`), for the heartbeat with this slug in Monitors, with the project-key
     * option on. `$duration` in seconds.
     */
    public function heartbeat(string $slug, string $status = 'ok', ?float $duration = null): void
    {
        $this->guard->run('heartbeat', null, fn () => $this->on('heartbeat')?->recorder->heartbeat($slug, $status, $duration));
    }

    /**
     * Runs `$fn` and says how it went, with how long it took: `error` if it throws, and the error reaches the app. A
     * promise is followed until it settles. Returns whatever `$fn` returns.
     *
     * @template T
     * @param callable(): T $fn
     * @return T
     */
    public function withHeartbeat(string $slug, callable $fn): mixed
    {
        $start = hrtime(true);
        $say = fn (string $status) => $this->heartbeat($slug, $status, (hrtime(true) - $start) / 1e9);
        try {
            $result = $fn();
        } catch (\Throwable $error) {
            $say('error');

            throw $error;
        }

        Promises::follow($result, static fn () => $say('ok'), static fn () => $say('error'));

        return $result;
    }

    /**
     * Waits for the flag rules for up to `$timeout` seconds. Never fails: `true` if they arrived.
     * On the web, the rules fetched by one request are kept for the next ones, so only the first one waits.
     */
    public function ready(float $timeout = 1.0): bool
    {
        return $this->guard->run('ready', false, fn (): bool => $this->on('ready')?->flusher->waitForRules($timeout) ?? false);
    }

    /**
     * Sends what is in the queue and waits for up to `$timeout` seconds. `true` if everything was sent. In a
     * command-line process, the metrics added up so far are sent too; on a page, they keep adding up on disk
     * until the minute is complete.
     */
    public function flush(float $timeout = 2.0): bool
    {
        // with the SDK not running, there is nothing to send
        return $this->guard->run('flush', false, fn (): bool => $this->send($timeout, true));
    }

    /**
     * The end of a piece of work inside a process that goes on (the request, the job, the message): sends
     * what was collected, and the metrics only if the minute is over.
     *
     * @internal for the framework integrations
     */
    public function endOfWork(float $timeout = 2.0): bool
    {
        return $this->guard->run('flush', false, fn (): bool => $this->send($timeout, false));
    }

    private function send(float $timeout, bool $closing): bool
    {
        $core = $this->core();
        $core?->recorder->sayBurst();

        return $core?->flusher->flush($timeout, $closing) ?? true;
    }

    /** `flush`, then turns off: after it, calls do nothing, and flags are decided with the last rules. */
    public function close(float $timeout = 2.0): bool
    {
        if ($this->closed) {
            return true;
        }
        // the end: the request span (if any) ends, and enters the queue before the last send
        Bridge::tell(static fn (TracingBridge $t) => $t->flush(true));
        $this->guard->run('close', null, fn () => $this->core?->recorder->sayBurst());
        $done = $this->core !== null ? $this->core->flusher->close($timeout) : $this->flush($timeout);
        $this->closed = true;
        $this->core?->hooks->remove();
        if (Bridge::$sink instanceof ClientSink && Bridge::$sink->isOf($this)) {
            Bridge::$sink = null;
        }

        return $done;
    }

    /**
     * How long to wait for a response's `Retry-After`, in seconds, or `null` if it is unusable.
     */
    public static function retryAfter(?string $header, float $now): ?float
    {
        return Api::retryAfter($header, $now);
    }

    // ----- for the framework integrations -----

    /**
     * A request starts: it is measured, and nothing of the previous one (user, fields, steps) reaches it. On the web,
     * `init` already starts its own, from the moment PHP received it; a framework integration calls this again, for a
     * worker that serves many.
     *
     * @internal for the framework integrations
     */
    public function beginRequest(mixed $method, mixed $start = null, mixed $path = null, mixed $userAgent = null): void
    {
        $this->guard->run('beginRequest', null, fn () => $this->scopes->beginWork(Device::of($userAgent), null, self::method($method)));
        $this->core()?->flusher->meter->beginRequest($method, $start, $path);
    }

    /**
     * A piece of work (a job, a message, a task) starts, from zero. `$inside` identifies a job that runs in the middle
     * of a request, which waits for it.
     *
     * @internal for the framework integrations
     */
    public function beginWork(?int $inside = null): void
    {
        $this->guard->run('beginWork', null, fn () => $this->scopes->beginWork(null, $inside));
    }

    private static function method(mixed $method): ?string
    {
        return is_string($method) && $method !== '' ? Text::cut(strtoupper($method), 16) : null;
    }

    /**
     * It ended, and what was sent with it is done.
     *
     * @internal for the framework integrations
     */
    public function endWork(?int $inside = null): void
    {
        $this->guard->run('endWork', null, fn () => $this->scopes->endWork($inside));
    }

    /**
     * The route template the framework matched (`/orders/{id}`), for the request measurement and the page of an event.
     * Never the actual URL.
     *
     * @internal for the framework integrations
     */
    public function requestRoute(string $template): void
    {
        $this->core()?->flusher->meter->route($template);
        $this->scopes->route($template);
    }

    /**
     * A request the app starts to make: returns what to call when it ends, with its status, or `null` with nobody to
     * tell. It becomes a step of the request that made it.
     *
     * @internal for the framework integrations and the tracing package
     *
     * @return (\Closure(?int): void)|null
     */
    public function outgoing(string $method, string $url): ?\Closure
    {
        $settings = $this->core()?->settings;
        $trail = $this->scopes->context()?->trail;
        if ($settings === null || !$settings->breadcrumbs || $trail === null || $this->guard->inside()) {
            return null;
        }
        $clean = Address::clean($url, $settings->fullPaths);

        return fn (?int $status) => $trail->http($this->clock->now(), strtoupper($method) ?: 'GET', $clean, $status);
    }

    /**
     * The response is out: records the duration. Counts once per request. No status means the client gave up
     * before the response.
     *
     * @internal for the framework integrations
     */
    public function endRequest(?int $status): void
    {
        $this->core()?->flusher->meter->endRequest($status);
    }

    /**
     * A field name that must not leave the app (under the `redact` policy): this is what lets an integration
     * that builds the message from a template replace `{password}` with `[redacted]`.
     *
     * @internal for the logging integrations
     */
    public function secretField(string $name): bool
    {
        try {
            return $this->policy()->isSecretName($name);
        } catch (\Throwable) {
            return true;
        }
    }

    // ----- for the tracing package -----

    /**
     * Puts an already redacted OTLP `resourceSpans` in the trace queue.
     *
     * @internal for the tracing package
     *
     * @param array<string, mixed> $resourceSpans
     */
    public function pushSpans(array $resourceSpans): void
    {
        $core = $this->core();
        if ($core === null) {
            return;
        }
        if ($core->settings->dryRun) {
            $this->alerts->print('(development, not sent) trace');

            return;
        }
        $core->flusher->queue('traces', Errors::json($resourceSpans), 1, !$this->guard->inside());
    }

    /**
     * The attributes of a span, with the same redaction as logs. Also works before `init` and after `close`:
     * a span can end at any time.
     *
     * @internal for the tracing package
     *
     * @param array<string, mixed> $attributes
     * @return array<string, mixed>
     */
    public function cleanAttributes(array $attributes): array
    {
        return (array) json_decode(Errors::json($this->policy()->cleanFields($attributes)), true);
    }

    /**
     * Who the app is, and the sampling fraction.
     *
     * @internal for the tracing package
     *
     * @return array{service: string, env: string, release: ?string, sample_rate: ?float}
     */
    public function resource(): array
    {
        $settings = $this->core?->settings;

        return [
            'service' => $settings->service ?? 'php',
            'env' => $settings->env ?? 'production',
            'release' => $settings?->release,
            'sample_rate' => $settings?->sampleRate,
        ];
    }

    /**
     * The requests that do not become a trace.
     *
     * @internal for the tracing package
     */
    public function routine(): Routine
    {
        return $this->core->settings->routine ?? new Routine();
    }

    /**
     * Does the address of an outgoing call keep its whole path?
     *
     * @internal for the tracing package
     */
    public function fullPaths(): bool
    {
        return $this->core->settings->fullPaths ?? false;
    }

    /**
     * Who gets the `traceparent`, as the app wrote it; `null` when it did not say.
     *
     * @internal for the tracing package
     */
    public function propagationTargets(): mixed
    {
        return $this->core?->settings->propagationTargets;
    }

    /** The configured redaction, or the default one without `init`. */
    private function policy(): Redact
    {
        return $this->core->settings->policy ?? new Redact();
    }
}
