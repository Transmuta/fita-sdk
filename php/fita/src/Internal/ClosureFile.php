<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The file name of a closure that Laravel serialized (`route:cache`, a queued closure): it is the closure's whole
 * source, `laravel-serializable-closure://function () { … }`, with the values typed in it. PHP writes that name in the
 * stack, in the name of the closure's function and in the message of a `TypeError`. A fixed name goes in its place.
 *
 * @internal
 */
final class ClosureFile
{
    public const NAME = 'laravel-serializable-closure';

    private const SOURCE = '/' . self::NAME . ':(?:\\\\?\/){2}.*+/s';

    /** The text with only the fixed name of those files. */
    public static function hide(string $text): string
    {
        if (!str_contains($text, self::NAME . ':')) {
            return $text;
        }
        // PHP knows each one it has read, and so where its name ends in the text
        $sources = [];
        foreach (get_included_files() as $file) {
            if (str_starts_with($file, self::NAME . '://')) {
                array_push($sources, $file, ...array_map(
                    static fn (int $flags): string => substr((string) json_encode($file, $flags | JSON_INVALID_UTF8_SUBSTITUTE), 1, -1),
                    [0, JSON_UNESCAPED_SLASHES, JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE],
                ));
            }
        }
        // the longest first: a source may be the beginning of another
        usort($sources, static fn (string $a, string $b): int => strlen($b) <=> strlen($a));
        $text = str_replace($sources, self::NAME, $text);

        // one that was cut, or read in another process: nothing says where it ends
        return preg_replace(self::SOURCE, self::NAME, $text) ?? Redact::REDACTED;
    }
}
