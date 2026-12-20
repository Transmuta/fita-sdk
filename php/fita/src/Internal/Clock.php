<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The SDK's clock. It exists so that tests can move through time without waiting: every wait and every
 * deadline goes through here, never straight to `microtime`.
 *
 * @internal
 */
final class Clock
{
    private readonly \Closure $now;
    private readonly \Closure $sleep;

    /**
     * @param (callable(): float)|null $now
     * @param (callable(float): void)|null $sleep
     */
    public function __construct(?callable $now = null, ?callable $sleep = null)
    {
        $this->now = $now !== null ? \Closure::fromCallable($now) : static fn (): float => microtime(true);
        $this->sleep = $sleep !== null
            ? \Closure::fromCallable($sleep)
            : static function (float $seconds): void {
                if ($seconds > 0) {
                    usleep((int) ($seconds * 1e6));
                }
            };
    }

    /**
     * Now, in seconds since 1970.
     *
     * @phpstan-impure
     */
    public function now(): float
    {
        return ($this->now)();
    }

    public function sleep(float $seconds): void
    {
        ($this->sleep)($seconds);
    }

    /** The time as Fita reads it: ISO 8601 in UTC, with milliseconds. */
    public static function iso(float $when): string
    {
        $seconds = (int) floor($when);

        return gmdate('Y-m-d\TH:i:s', $seconds) . sprintf('.%03dZ', (int) (($when - $seconds) * 1000));
    }
}
