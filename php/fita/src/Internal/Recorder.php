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
        $data = [];
        foreach ($fields as $k => $v) {
            $data[(string) $k] = $v;
        }
        $data = array_merge($data, $this->base());
        $data['dt'] = Clock::iso($this->clock->now());
        $data['level'] = $level;
        // a message built from a template ("login {password}") carries the field's raw value: the part that came
        // from a field with a secret name is sent redacted, like the field itself
        $data['message'] = $this->settings->policy->scrubMessage($message, $fields);
        if ($origin !== null) {
            $data['logger'] = $origin;
        }
        $this->enqueue('logs', 'log', $data, $priority, Errors::json(...));
    }

    /**
     * An error, in Sentry's format. Returns the event id; the same error again (sent by the app, and then by the
     * framework's handler) returns the id from the first time, and is not sent.
     *
     * @param array<array-key, mixed> $fields
     * @param bool $handled did the app handle it?
     * @param string $mechanism who caught it
     * @param list<array<string, mixed>>|null $values the chain already built (the fatal error, which is not an object)
     */
    public function capture(mixed $error, array $fields, bool $handled, string $mechanism = 'generic', ?array $values = null): string
    {
        if (is_object($error) && isset($this->captured[$error])) {
            return $this->captured[$error];
        }
        $id = Errors::eventId();
        if (is_object($error)) {
            $this->captured[$error] = $id;
        }
        // an array or object the app passed in place of the error becomes JSON: its fields are redacted first
        $structure = is_array($error) || (is_object($error) && !$error instanceof \Throwable && !$error instanceof \Stringable && !$error instanceof \Closure);
        $values ??= Errors::exceptionValues($structure ? $this->settings->policy->clean($error) ?? 'null' : $error);
        if ($values !== []) {
            $values[count($values) - 1]['mechanism'] = ['type' => $mechanism, 'handled' => $handled];
        }
        $event = $this->errorEvent($id, $values, $fields, $handled);
        Bridge::tell(static fn (TracingBridge $t) => $t->onError($error ?? ($values[count($values) - 1]['value'] ?? 'error')));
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
            $data['user_id'] = $scope['user']['id'];
            $data += self::flagFields($scope['flags']);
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
     * @param array<array-key, mixed> $fields
     * @return array<string, mixed>
     */
    private function errorEvent(string $id, array $values, array $fields, bool $handled): array
    {
        $scope = $this->scopes->current();
        $event = [
            'event_id' => $id,
            'timestamp' => $this->clock->now(),
            'platform' => 'php',
            'level' => $handled ? 'error' : 'fatal',
            'environment' => $this->settings->env,
            'server_name' => $this->settings->serverName,
            'exception' => ['values' => $values],
            'tags' => ['service' => $this->settings->service] + self::flagFields($scope['flags'] ?? []),
            'extra' => (object) $fields,
            'contexts' => [
                'runtime' => ['name' => 'php', 'version' => PHP_VERSION, 'sapi' => PHP_SAPI],
                'os' => ['name' => PHP_OS_FAMILY],
            ],
            'sdk' => Settings::SDK,
        ];
        if ($this->settings->release !== null) {
            $event['release'] = $this->settings->release;
        }
        $span = Bridge::tell(static fn (TracingBridge $t) => $t->current());
        if ($span !== null) {
            $event['contexts']['trace'] = ['trace_id' => $span[0], 'span_id' => $span[1]];
        }
        if ($scope !== null) {
            $event['user'] = ['id' => $scope['user']['id']];
            if (isset($scope['user']['email'])) {
                $event['user']['email'] = $scope['user']['email'];
            }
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
