<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * Builds each log, error and event, with the current user, flags and span, and puts it in the queue.
 *
 * Everything goes through the same funnel (`enqueue`): the app's `before_send`, then the redaction, and only then
 * the queue. Redaction comes last so that not even the app's code can send a password by accident.
 *
 * @internal
 */
final class Recorder
{
    /** The text of the SDK's own log that says what the burst cap dropped. */
    private const DROPPED = 'fita: %d logs dropped by the burst cap';

    private readonly Burst $burst;

    /** @var \WeakMap<object, string> the errors already sent, so the same error is not sent twice */
    private \WeakMap $captured;

    /** @param \Closure(string, string, int): void $queue puts a ready body in the queue: its name, the body and the priority */
    public function __construct(
        private readonly Settings $settings,
        private readonly Scopes $scopes,
        private readonly Clock $clock,
        private readonly Alerts $alerts,
        private readonly \Closure $queue,
    ) {
        $this->captured = new \WeakMap();
        $this->burst = new Burst($settings->burst['max'], $settings->burst['period']);
    }

    /**
     * A log, if its level is at or above the minimum.
     *
     * @param array<array-key, mixed> $fields
     * @param string|null $origin where it came from (the Monolog channel, PHP)
     */
    public function log(string $level, string $message, array $fields, ?string $origin = null): void
    {
        $priority = Settings::LEVELS[$level];
        if ($priority < $this->settings->minLevel) {
            return;
        }
        // a message built from a template ("login {password}") carries the field's raw value: the part that came
        // from a field with a secret name is sent redacted, like the field itself
        $message = $this->settings->policy->scrubMessage($message, $fields);
        // a framework, or the app, logs the error's own message, with the values a database driver wrote in it
        $message = ($fields['error'] ?? null) instanceof \Throwable ? DriverMessage::scrub($message, $fields['error'], $this->settings->policy) : DriverMessage::text($message, $this->settings->policy);
        $fields = DriverMessage::fields($fields, $this->settings->policy);
        $now = $this->clock->now();
        $context = $this->scopes->context();
        if ($this->settings->breadcrumbs) {
            $logger = $origin ?? $fields['logger'] ?? null;
            $context?->trail->log($now, $level, $message, $this->settings->policy, is_string($logger) ? $logger : null);
        }
        ['keep' => $keep, 'dropped' => $dropped] = $this->burst->admit($now, $priority >= Settings::LEVELS['warn']);
        $this->sayDropped($dropped);
        if (!$keep) {
            return;
        }
        $data = [];
        foreach ([$context->fields ?? [], $fields] as $group) {
            foreach ($group as $k => $v) {
                $data[(string) $k] = $v;
            }
        }
        $data = array_merge($data, $this->base(), ['dt' => Clock::iso($now), 'level' => $level, 'message' => $message]);
        if ($origin !== null) {
            $data['logger'] = $origin;
        }
        $this->enqueue('logs', 'log', $data, $priority, Errors::json(...));
    }

    /**
     * A log that came as text from a logger or from PHP: a line the app wrote as JSON becomes its message, its level and
     * its fields (`LogLine`).
     *
     * @param array<array-key, mixed> $fields
     */
    public function line(string $level, string $text, array $fields, ?string $origin): void
    {
        $line = LogLine::read($text, $level);
        if ($line === null) {
            $this->log($level, $text, $fields, $origin);
        } else {
            $this->log($line['level'], $line['message'], array_replace($line['fields'], $fields), $origin);
        }
    }

    /** Says what the burst cap dropped and nobody said yet, before a send. */
    public function sayBurst(): void
    {
        $this->sayDropped($this->burst->drain());
    }

    /** The SDK's own warn log with how many logs the burst cap dropped, which does not count against it. */
    private function sayDropped(int $dropped): void
    {
        if ($dropped === 0) {
            return;
        }
        $message = sprintf(self::DROPPED, $dropped);
        $this->alerts->alert('burst', $message . ' (burst option). The ones over it do not reach Fita.');
        $data = $this->base() + ['dt' => Clock::iso($this->clock->now()), 'level' => 'warn', 'message' => $message, 'fita.dropped' => $dropped];
        $this->enqueue('logs', 'log', $data, Settings::LEVELS['warn'], Errors::json(...));
    }

    /**
     * A heartbeat of Monitors, in the errors queue. A slug that will not do sends nothing, with a warning.
     *
     * @param float|null $duration in seconds
     */
    public function heartbeat(string $slug, string $status, ?float $duration): void
    {
        $body = Heartbeat::body($slug, $status, $duration, $this->settings->env, $this->settings->release);
        if ($body === null) {
            $this->alerts->alert('heartbeat', 'heartbeat needs the heartbeat\'s slug, with up to ' . Heartbeat::MAX_SLUG . ' characters: nothing was sent.');
        } elseif ($this->settings->dryRun) {
            $this->alerts->print('(development, not sent) check-in ' . $body['monitor_slug'] . ' ' . $body['status']);
        } else {
            ($this->queue)('errors', Heartbeat::envelope($body, $this->clock->now()), Settings::LEVELS['error']);
        }
    }

    /**
     * An error, in Sentry's format. Returns the event id, or `null` for one the app chose to ignore (`ignore_errors`); the same error again (sent by the app, and then by the
     * framework's handler) returns the id from the first time, and is not sent.
     *
     * @param array<array-key, mixed> $fields
     * @param bool $handled did the app handle it?
     * @param string $mechanism who caught it
     * @param non-empty-list<array<string, mixed>>|null $values the chain already built (the fatal error, which is not an object)
     */
    public function capture(mixed $error, array $fields, bool $handled, string $mechanism = 'generic', ?array $values = null): ?string
    {
        if (is_object($error) && isset($this->captured[$error])) {
            return $this->captured[$error];
        }
        // an array or object the app passed in place of the error becomes JSON: its fields are redacted first
        $structure = is_array($error) || (is_object($error) && !$error instanceof \Throwable && !$error instanceof \Stringable && !$error instanceof \Closure);
        $values ??= Errors::exceptionValues($structure ? $this->settings->policy->clean($error) ?? 'null' : $error, $this->settings->policy);
        $last = array_key_last($values);
        $seen = $values[$last]['value'] ?? '';
        if ($this->settings->ignoreErrors->matches((string) ($values[$last]['type'] ?? ''), (string) $seen)) {
            return null;
        }
        $id = Errors::eventId();
        if (is_object($error)) {
            $this->captured[$error] = $id;
        }
        $values[$last]['mechanism'] = ['type' => $mechanism, 'handled' => $handled];
        $event = $this->errorEvent($id, $values, $error, $fields, $handled);
        Bridge::tell(static fn (TracingBridge $t) => $t->onError($error ?? $seen));
        $this->enqueue('errors', 'error', $event, Settings::LEVELS['error'], fn (\stdClass $d): string => Errors::envelope($d, $id, Settings::SDK, $this->clock->now()));

        return $id;
    }

    /**
     * An Analytics event.
     *
     * @param array<string, mixed> $data
     * @param int $priority what leaves a full queue first has the lowest
     */
    public function event(array $data, int $priority = 2): void
    {
        $payload = array_merge($data, ['env' => $this->settings->env, 'dt' => Clock::iso($this->clock->now())]);
        $this->enqueue('events', 'event', $payload, $priority, Errors::json(...));
    }

    /**
     * The user in server-side Analytics: the device is the user, and the visit is the server.
     *
     * @return array<string, string>
     */
    public static function person(string $id): array
    {
        return ['person_id' => Text::cut($id, 128), 'visitor_id' => Text::cut($id, 64), 'session_id' => 'server'];
    }

    /**
     * What every log carries: who the app is, the user, their flags and the active span.
     *
     * @return array<string, mixed>
     */
    private function base(): array
    {
        $data = ['service' => $this->settings->service, 'env' => $this->settings->env];
        if ($this->settings->release !== null) {
            $data['release'] = $this->settings->release;
        }
        $scope = $this->scopes->current();
        if ($scope !== null) {
            $data['user_id'] = $scope->id;
            $data += self::flagFields($scope->flags);
        }
        $span = Bridge::tell(static fn (TracingBridge $t) => $t->current());
        if ($span !== null) {
            [$data['trace_id'], $data['span_id']] = $span;
        }

        return $data;
    }

    /**
     * Sentry's error event.
     *
     * @param list<array<string, mixed>> $values
     * @param mixed $error what `$values` came from
     * @param array<array-key, mixed> $fields
     * @return array<string, mixed>
     */
    private function errorEvent(string $id, array $values, mixed $error, array $fields, bool $handled): array
    {
        // a framework's error handler runs outside `withUser`: there, what was around the error when it left is used.
        // The context is the one it left, the closest to where it happened
        $around = $this->scopes->around($error);
        $scope = $this->scopes->current() ?? $around['user'] ?? null;
        $context = $around['context'] ?? $this->scopes->context();
        $details = [];
        foreach (ErrorDetails::of($error) as $name => $value) {
            $details['error.' . $name] = $value;
        }
        $event = [
            'event_id' => $id,
            'timestamp' => $this->clock->now(),
            'platform' => 'php',
            'level' => $handled ? 'error' : 'fatal',
            'environment' => $this->settings->env,
            'server_name' => $this->settings->serverName,
            'exception' => ['values' => $values],
            'tags' => ['service' => $this->settings->service] + self::flagFields($scope->flags ?? []),
            'extra' => (object) array_replace($context->fields ?? [], $details, DriverMessage::fields($fields, $this->settings->policy)),
            'contexts' => [
                'runtime' => ['name' => 'php', 'version' => PHP_VERSION, 'sapi' => PHP_SAPI],
                'os' => ['name' => PHP_OS_FAMILY],
            ],
            'sdk' => Settings::SDK,
        ];
        if ($this->settings->release !== null) {
            $event['release'] = $this->settings->release;
        }
        // an error the framework caught says which request it broke: the route's template, never the address, where a
        // segment can carry a token or an email
        $request = $handled ? [] : array_filter(['method' => $context?->method, 'url' => $context?->route]);
        if ($request !== []) {
            $event['request'] = $request;
        }
        $crumbs = $this->settings->breadcrumbs ? $context?->trail->values() ?? [] : [];
        if ($crumbs !== []) {
            $event['breadcrumbs'] = ['values' => $crumbs];
        }
        $span = Bridge::tell(static fn (TracingBridge $t) => $t->current()) ?? $around['span'] ?? null;
        if ($span !== null) {
            $event['contexts']['trace'] = ['trace_id' => $span[0], 'span_id' => $span[1]];
        }
        if ($scope !== null) {
            $event['user'] = ['id' => $scope->id] + array_intersect_key($scope->traits, ['email' => true]);
        }

        return $event;
    }

    /**
     * The variant of each flag, as a field (`flag.<name>`).
     *
     * @param array<string, string> $flags
     * @return array<string, string>
     */
    private static function flagFields(array $flags): array
    {
        $out = [];
        foreach ($flags as $name => $variant) {
            $out['flag.' . $name] = $variant;
        }

        return $out;
    }

    /**
     * Runs the item through `before_send` and the redaction, and puts it in the `$lane` queue.
     *
     * @param string $type what `before_send` sees: `log`, `error` or `event`
     * @param array<string, mixed> $data
     * @param \Closure(\stdClass): string $toBody
     */
    private function enqueue(string $lane, string $type, array $data, int $priority, \Closure $toBody): void
    {
        $ready = $this->prepare($type, $data);
        if ($ready === null) {
            return;
        }
        if ($this->settings->dryRun) {
            $this->alerts->print('(development, not sent) ' . $type . ' ' . Errors::json($ready));

            return;
        }
        ($this->queue)($lane, $toBody($ready), $priority);
    }

    /**
     * The item after `before_send` and the redaction, or `null` if the app dropped it.
     *
     * @param array<string, mixed> $data
     */
    private function prepare(string $type, array $data): ?\stdClass
    {
        $item = ['type' => $type, 'data' => $data];
        $current = $item;
        if ($this->settings->beforeSend !== null) {
            try {
                $current = ($this->settings->beforeSend)($item);
            } catch (\Throwable $error) {
                $this->alerts->alert('before_send', 'before_send threw an error, and the item was sent without it: ' . $error->getMessage());
            }
        }
        if (!is_array($current) || !is_array($current['data'] ?? null)) {
            return null;
        }

        return $this->settings->policy->cleanItem($type, $current['data']);
    }
}
