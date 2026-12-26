<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The burst cap on logs (`contract/burst.json`): a loop that logs without stopping spends the plan's GB before anyone
 * sees it. Within a window of `period` seconds, at most `max` logs go out; the window starts with the first log after
 * the previous one ended. What was dropped is said once, in a log of the SDK's own. Logs at warn and above count
 * apart: a flood of info cannot bury them. `max` 0 turns it off.
 *
 * @internal
 *
 * @phpstan-type Window array{start: ?float, count: int, dropped: int}
 */
final class Burst
{
    private const EMPTY = ['start' => null, 'count' => 0, 'dropped' => 0];

    /** @var array{0: Window, 1: Window} the logs below warn, and the others */
    private array $windows = [self::EMPTY, self::EMPTY];

    public function __construct(private readonly int $max, private readonly float $period)
    {
    }

    /**
     * Does the log written at `$now` go out, and how many did the window before it drop (to say first)?
     *
     * @return array{keep: bool, dropped: int}
     */
    public function admit(float $now, bool $urgent): array
    {
        if ($this->max <= 0) {
            return ['keep' => true, 'dropped' => 0];
        }
        $window = &$this->windows[$urgent ? 1 : 0];
        $dropped = 0;
        if ($window['start'] === null || $now >= $window['start'] + $this->period) {
            $dropped = $window['dropped'];
            $window = ['start' => $now] + self::EMPTY;
        }
        $keep = $window['count'] < $this->max;
        $window[$keep ? 'count' : 'dropped']++;

        return ['keep' => $keep, 'dropped' => $dropped];
    }

    /** How many were dropped and not said yet (at the flush); the window goes on, counting the drops from zero. */
    public function drain(): int
    {
        $dropped = $this->windows[0]['dropped'] + $this->windows[1]['dropped'];
        $this->windows[0]['dropped'] = $this->windows[1]['dropped'] = 0;

        return $dropped;
    }
}
