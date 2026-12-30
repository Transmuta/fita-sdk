<?php

declare(strict_types=1);

namespace FitaSh\Tests\Support;

/**
 * The cost of a search, measured by how the time grows with the text (`cost_growth`, in the contract): a slow machine
 * passes, and a quadratic rule does not.
 */
final class Growth
{
    /**
     * A text in repeated pieces, `[text, times]`, with the times divided by `$part`.
     *
     * @param list<array{string, int}> $pieces
     */
    public static function text(array $pieces, int $part = 1): string
    {
        return implode('', array_map(static fn (array $p): string => str_repeat($p[0], max(1, intdiv($p[1], $part))), $pieces));
    }

    /**
     * How many times longer the whole text takes than a part of it, up to the first measure within `max_ratio`.
     *
     * @param array{part: int, max_ratio: int, tries: int, max_ms: int} $limits
     * @param list<array{string, int}> $pieces
     * @param \Closure(string): mixed $run
     */
    public static function ratio(array $limits, array $pieces, \Closure $run): float
    {
        $whole = self::text($pieces);
        $small = self::text($pieces, $limits['part']);
        $best = INF;
        for ($i = 0; $i < $limits['tries'] && $best > $limits['max_ratio']; $i++) {
            $few = self::time($limits, $small, $run);
            $best = min($best, self::time($limits, $whole, $run) / $few);
        }

        return $best;
    }

    /**
     * The milliseconds of one run, as the best of `tries`, each with enough runs for the clock to see.
     *
     * @param array{part: int, max_ratio: int, tries: int, max_ms: int} $limits
     * @param \Closure(string): mixed $run
     */
    private static function time(array $limits, string $text, \Closure $run): float
    {
        $best = INF;
        for ($i = 0; $i < $limits['tries']; $i++) {
            $runs = 0;
            $start = self::cpu();
            do {
                $run($text);
                $runs++;
                $spent = self::cpu() - $start;
            } while ($spent < 1);
            $best = min($best, $spent / $runs);
            if ($best > $limits['max_ms']) {
                throw new \RuntimeException('took ' . round($best) . ' ms');
            }
        }

        return $best;
    }

    /** The processor's time, and not the clock's: a busy machine does not make the search slower. */
    private static function cpu(): float
    {
        $use = (array) getrusage();

        return ($use['ru_utime.tv_sec'] + $use['ru_stime.tv_sec']) * 1e3 + ($use['ru_utime.tv_usec'] + $use['ru_stime.tv_usec']) / 1e3;
    }
}
