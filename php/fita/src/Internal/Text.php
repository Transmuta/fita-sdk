<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The text helpers everyone here uses.
 *
 * @internal
 */
final class Text
{
    /**
     * The text of a simple value, the way PHP writes it, but without the warning that 8.5 gives for NAN: an app
     * error handler that throws on every warning (Laravel's) would lose the whole log.
     */
    public static function of(bool|int|float|string|\Stringable $value): string
    {
        return is_float($value) && is_nan($value) ? 'NAN' : (string) $value;
    }

    /**
     * The text up to `$max` bytes, without leaving half a character at the cut: it would come out as `�`
     * (`contract/text.json`). Does not need `mbstring`, which is optional in PHP.
     */
    public static function cut(string $value, int $max): string
    {
        if (strlen($value) <= $max) {
            return $value;
        }
        $end = $max;
        // a continuation byte right after the cut says it fell in the middle of a character, which starts up to
        // 3 bytes earlier
        while ($end > 0 && $end > $max - 3 && (ord($value[$end]) & 0xC0) === 0x80) {
            $end--;
        }

        return substr($value, 0, $end);
    }
}
