<?php

declare(strict_types=1);

namespace FitaSh;

use FitaSh\Internal\Alerts;
use FitaSh\Internal\Api;
use FitaSh\Internal\Bridge;
use FitaSh\Internal\ClientSink;
use FitaSh\Internal\Clock;
use FitaSh\Internal\Core;
use FitaSh\Internal\Errors;
use FitaSh\Internal\Guard;
use FitaSh\Internal\Http;
use FitaSh\Internal\Recorder;
use FitaSh\Internal\Redact;
use FitaSh\Internal\Scopes;
use FitaSh\Internal\Settings;
use FitaSh\Internal\SettingsReader;
use FitaSh\Internal\Text;
use FitaSh\Internal\TracingBridge;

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
        $settings = (new SettingsReader($this->alerts, $this->http))->read($options);
        if ($settings === null) {
            return;
        }
        $this->core = new Core($settings, $this->http, $this->clock, $this->alerts, $this->guard, $this->scopes, $this->mode);
        Bridge::$sink = new ClientSink($this);
        $this->core->hooks->install($settings, $this->mode, $this->core->recorder, $this->core->flusher);
    }

    /**
     * A debug log: in `production`, it is only sent when `log_level` is `debug`.
     *
     * @param array<array-key, mixed> $fields
     */
    public function debug(string|\Stringable $message, array $fields = []): void
    {
        $this->guard->run('debug', null, fn () => $this->core()?->recorder->log('debug', (string) $message, $fields));
    }

    /**
     * A log of something that happened.
     *
     * @param array<array-key, mixed> $fields
     */
    public function info(string|\Stringable $message, array $fields = []): void
    {
        $this->guard->run('info', null, fn () => $this->core()?->recorder->log('info', (string) $message, $fields));
    }

    /**
     * A log of something that deserves attention but did not break.
     *
     * @param array<array-key, mixed> $fields
     */
    public function warn(string|\Stringable $message, array $fields = []): void
    {
        $this->guard->run('warn', null, fn () => $this->core()?->recorder->log('warn', (string) $message, $fields));
    }

    /**
     * An error log. For an error with its stack, grouped in Fita, use `captureError`.
     *
     * @param array<array-key, mixed> $fields
     */
    public function error(string|\Stringable $message, array $fields = []): void
    {
        $this->guard->run('error', null, fn () => $this->core()?->recorder->log('error', (string) $message, $fields));
    }

    /**
     * A log with the given level and origin (the `logger`): this is what the PSR-3 adapter uses. An unknown
     * level becomes `info`.
     *
     * @param array<array-key, mixed> $fields
     */
    public function logAs(string $level, string|\Stringable $message, array $fields = [], ?string $origin = null): void
    {
        $level = isset(Settings::LEVELS[$level]) ? $level : 'info';
        $this->guard->run('log', null, fn () => $this->core()?->recorder->log($level, (string) $message, $fields, $origin));
    }

    /**
     * Sends an error. Returns the event id (the same one Fita shows), or `null`.
     *
     * @param array<array-key, mixed> $fields
     */
    public function captureError(mixed $error, array $fields = []): ?string
    {
        if ($error === null) {
            return null;
        }

        return $this->guard->run('captureError', null, fn () => $this->core()?->recorder->capture($error, $fields, true));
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
     * Says who the user is (`email`, `name` and `company` in `$traits`). Inside `withUser` for the same
     * user, the email and company also count for flags.
     *
     * @param array{email?: string, name?: string, company?: string} $traits
     */
    public function identify(string|int $id, array $traits = []): void
    {
        $this->guard->run('identify', null, function () use ($id, $traits): void {
            $person = (string) $id;
            $core = $this->core();
            if ($person === '' || $core === null) {
                return;
            }
            $this->scopes->identify($person, $traits);
            // the name stays in the app: only the email and company are sent
            $sent = array_filter(['email' => $traits['email'] ?? null, 'company' => $traits['company'] ?? null], static fn (mixed $v): bool => $v !== null);
            $core->recorder->event(['type' => 'identify', 'traits' => (object) $sent] + Recorder::person($person));
        });
    }

    /**
     * A custom event. The `revenue` property, in Brazilian reais, becomes revenue.
     *
     * @param array<array-key, mixed> $properties
     */
    public function track(string $event, array $properties = []): void
    {
        $this->guard->run('track', null, function () use ($event, $properties): void {
            if ($event === '') {
                return;
            }
            $scope = $this->scopes->current();
            $who = $scope !== null ? Recorder::person($scope['user']['id']) : ['visitor_id' => 'server', 'session_id' => 'server'];
            $this->core()?->recorder->event(['type' => 'event', 'name' => Text::cut($event, 200), 'properties' => (object) $properties] + $who);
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
            $core = $this->core();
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
            $decision = $this->core?->flusher->flags->decide($name);
            if ($decision === null) {
                return $fallback;
            }

            return $decision['kind'] === 'config' ? $decision['value'] : $decision['variant'];
        });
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
            $user = (string) $id;
            $this->scopes->setRequest($user);
            if ($user !== '') {
                Bridge::tell(static fn (TracingBridge $t) => $t->onUser($user));
            }
        });
    }

    /**
     * Runs `$fn` as the user `$id`: the flags, logs, errors and events inside it carry the user. Returns
     * whatever `$fn` returns; an error from `$fn` belongs to the app, and reaches it.
     *
     * @template T
     * @param callable(): T $fn
     * @return T
     */
    public function withUser(string|int|null $id, callable $fn): mixed
    {
        $user = (string) $id;
        if ($user === '') {
            return $fn();
        }
        $this->scopes->enter($user);
        try {
            Bridge::tell(static fn (TracingBridge $t) => $t->onUser($user));

            return $fn();
        } finally {
            $this->scopes->leave();
        }
    }

    /**
     * Waits for the flag rules for up to `$timeout` seconds. Never fails: `true` if they arrived.
     * On the web, the rules fetched by one request are kept for the next ones, so only the first one waits.
     */
    public function ready(float $timeout = 1.0): bool
    {
        return $this->guard->run('ready', false, fn (): bool => $this->core()?->flusher->waitForRules($timeout) ?? false);
    }

    /**
     * Sends what is in the queue and waits for up to `$timeout` seconds. `true` if everything was sent. In a
     * command-line process, the metrics added up so far are sent too; on a page, they keep adding up on disk
     * until the minute is complete.
     */
    public function flush(float $timeout = 2.0): bool
    {
        // with the SDK not running, there is nothing to send
        return $this->guard->run('flush', false, fn (): bool => $this->core()?->flusher->flush($timeout, true) ?? true);
    }

    /**
     * The end of a piece of work inside a process that goes on (the request, the job, the message): sends
     * what was collected, and the metrics only if the minute is over.
     *
     * @internal for the framework integrations
     */
    public function endOfWork(float $timeout = 2.0): bool
    {
        return $this->guard->run('flush', false, fn (): bool => $this->core()?->flusher->flush($timeout, false) ?? true);
    }

    /** `flush`, then turns off: after it, calls do nothing, and flags are decided with the last rules. */
    public function close(float $timeout = 2.0): bool
    {
        if ($this->closed) {
            return true;
        }
        // the end: the request span (if any) ends, and enters the queue before the last send
        Bridge::tell(static fn (TracingBridge $t) => $t->flush(true));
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
     * Starts measuring a request. On the web, `init` already starts its own, from the moment PHP received
     * it; a framework integration calls this again, for a worker that serves many.
     *
     * @internal for the framework integrations
     */
    public function beginRequest(mixed $method, mixed $start = null): void
    {
        $this->core()?->flusher->meter->beginRequest($method, $start);
    }

    /**
     * The route template the framework matched (`/orders/{id}`), for the request measurement. Never the
     * actual URL.
     *
     * @internal for the framework integrations
     */
    public function requestRoute(string $template): void
    {
        $this->core()?->flusher->meter->route($template);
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

    /** The configured redaction, or the default one without `init`. */
    private function policy(): Redact
    {
        return $this->core->settings->policy ?? new Redact();
    }
}
