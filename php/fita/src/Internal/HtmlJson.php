<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * A value as JSON that can go inside the page's HTML, in a `<script>` or an attribute: `<`, `>` and `&` become their
 * `\u` escapes, so nothing in a value (a flag's value is written in Fita, not in the app) can close the tag, and
 * U+2028 and U+2029, which end a line in older JavaScript, too. It reads back as the same value.
 *
 * @internal
 */
final class HtmlJson
{
    /** What JSON cannot say becomes `null`; it never throws. */
    public static function of(mixed $value): string
    {
        try {
            // PHP escapes U+2028 and U+2029 on its own, with JSON_UNESCAPED_UNICODE too
            $json = json_encode($value, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES | JSON_HEX_TAG | JSON_HEX_AMP | JSON_INVALID_UTF8_SUBSTITUTE);
            // @phpstan-ignore catch.neverThrown (the app's own JsonSerializable may throw)
        } catch (\Throwable) {
            return 'null';
        }

        return is_string($json) ? $json : 'null';
    }
}
