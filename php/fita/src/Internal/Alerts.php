<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The SDK's warnings for whoever looks after the app, in the PHP error log.
 *
 * At most one per minute for each subject, counting the other requests (through what is kept between
 * requests, the `Store`). It does not go through `set_error_handler`, so the warning does not come back to
 * Fita as a log.
 *
 * @internal
 */
final class Alerts
{
    private const PREFIX = '[fita]';

    /** Keeps the warnings already given from one request to the next; without it, only this one counts. */
    public ?Store $store = null;

    /** @var array<string, float> when the last warning of each subject was given */
    private array $warned = [];

    private readonly \Closure $writer;

    /** @param (callable(string): void)|null $writer */
    public function __construct(private readonly Clock $clock, ?callable $writer = null)
    {
        $this->writer = $writer !== null
            ? \Closure::fromCallable($writer)
            : static function (string $line): void {
                error_log($line);
            };
    }

    /** Warns, if this subject has not warned in the last `$every` seconds. */
    public function alert(string $topic, string $message, int $every = 60): void
    {
        try {
            $now = $this->clock->now();
            $last = $this->warned[$topic] ?? null;
            if ($last !== null && $last > $now - $every) {
                return;
            }
            $this->warned[$topic] = $now;
            if ($this->store !== null && !$this->store->once('warn:' . $topic, $every)) {
                return;
            }
            $this->print($message);
        } catch (\Throwable) {
            // not even the warning takes the app down
        }
    }

    /** Always writes, without counting by subject: what `development` shows instead of sending. */
    public function print(string $message): void
    {
        try {
            ($this->writer)(self::PREFIX . ' ' . $message);
        } catch (\Throwable) {
            // not even the write takes the app down
        }
    }

    /**
     * What shows up in a `var_dump` of any part of the SDK, since they all hold the alerts: without the
     * `$writer`, which can bring along the whole object of whoever passed it.
     *
     * @return array<string, mixed>
     */
    public function __debugInfo(): array
    {
        return ['warned' => $this->warned];
    }
}
