<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * An object the app turned into text (a `json_encode` in the message, a `print_r`, a `var_export`, a dump from
 * another language): the value of a field with a secret name disappears, and the rest of the text stays.
 *
 * The rule is the one in `objects_about`, in `contract/redact.json`. It is a single pass, with no expression that
 * backtracks, and it skips what it has already redacted. `var_dump` is out of its reach: it writes the type and
 * the size before the value, on the line below.
 *
 * @internal
 */
final class Objects
{
    /**
     * A space inside a line: the ones of the keyboard, and the ones a text gets from a page, a document or a phone
     * (`spaces`, in `contract/redact.json`).
     */
    public const BLANK = '(?:[ \t\x0B\f]|' . StatementStart::UNUSUAL . ')';

    /**
     * The name, what closes it (the quote, with the backslashes of a JSON inside another, or `print_r`'s `]`), and
     * the separator, which does not count when followed by another (`Token::create`, `$token == 1`). The last group
     * is the quote that opens the value. With the `(?<!…)`, the search only starts at the beginning of a name.
     */
    private const FIELD = '/(?<![A-Za-z0-9_-])([A-Za-z0-9_-]++)(?:(\\\\*+["\'])|(\]))?+' . self::BLANK . '*+(=>|:|=(?!>))(?![:=])(' . self::BLANK . '*+)(?=(\\\\*+["\'])?)/';

    /**
     * What opens, what closes and the quote, since brackets inside it do not count. The `(?<!…)` reads each run of
     * backslashes only once.
     */
    private const NESTED = '/([{\[])|([}\]])|(?<!\\\\)\\\\*+["\']/';

    /** What comes before a field's name. */
    private const OPENING = '{[(,';

    /**
     * The redacted text, or `null` if PCRE did not finish the search. `$cover` gives what goes in the place of a value,
     * instead of the mark.
     *
     * @param (\Closure(string): string)|null $cover
     */
    public static function hide(string $text, Redact $policy, ?\Closure $cover = null): ?string
    {
        $out = '';
        $last = $at = 0;
        while (($found = preg_match(self::FIELD, $text, $m, PREG_OFFSET_CAPTURE | PREG_UNMATCHED_AS_NULL, $at)) === 1) {
            $start = $m[0][1];
            $at = $start + strlen((string) $m[0][0]);
            $closing = $m[2][0] ?? null;
            $bracket = isset($m[3][0]);
            $mark = $m[6][0] ?? null;
            // `name:value`, as Go writes a map: with a plain space after it, it may be prose, and `token://` is a URL
            $gap = (string) $m[5][0];
            $glued = $m[4][0] === ':' && !str_starts_with($gap, ' ') && substr_compare($text, '//', $at, 2) !== 0;
            $before = $start > 0 ? $text[$start - 1] : '';
            $opened = self::opens(self::beforeBlank($text, $start));
            $isField = match (true) {
                $bracket => $before === '[' && $m[4][0] === '=>',
                $closing !== null => $before === $closing[-1],
                // with nothing to say so, it is prose: "the token: expired yesterday"
                default => $mark !== null || $glued || $opened,
            };
            if (!$isField || !$policy->isSecretName((string) $m[1][0])) {
                continue;
            }
            $hidden = Redact::REDACTED;
            if ($mark !== null) {
                $end = self::endOfQuoted($text, $at + strlen($mark), $mark);
                $hidden = $mark . $hidden . ($end !== null ? $mark : '');
            } elseif ($at < strlen($text) && ($text[$at] === '{' || $text[$at] === '[')) {
                $end = self::endOfNested($text, $at);
            } else {
                // bare: after `[name] =>`, the whole line; with the quote on the name or the colon glued to it, up to a
                // space too, unless an unusual one is before it and may be in it; in the others, up to the `)`
                $stop = match (true) {
                    $bracket => "\r\n",
                    $glued && $closing === null && $gap !== '' && $gap[0] !== "\t" && $opened => ",}]\r\n",
                    $closing !== null || $glued => ",}] \r\n",
                    default => ",}])\r\n",
                };
                $size = self::endOfBare($text, $at, $stop) - $at;
                if ($size === 0 || !$policy->isSecretName((string) $m[1][0], Redact::bareValue(substr($text, $at, $size)))) {
                    continue;
                }
                $end = $at + $size;
            }
            // what does not close (text that was cut) disappears to the end
            $end ??= strlen($text);
            $out .= substr($text, $last, $at - $last) . ($cover === null ? $hidden : $cover(substr($text, $at, $end - $at)));
            $last = $at = $end;
        }
        if ($found === false) {
            return null;
        }

        return $last === 0 ? $text : $out . substr($text, $last);
    }

    /** Where the value of a field that starts at `$start` ends, whatever it is: quoted, a list, an object or bare. */
    public static function endOfValue(string $text, int $start): int
    {
        if (preg_match('/\G\\\\*+["\']/', $text, $m, 0, $start) === 1) {
            return self::endOfQuoted($text, $start + strlen($m[0]), $m[0]) ?? strlen($text);
        }
        if (in_array($text[$start] ?? '', ['{', '['], true)) {
            return self::endOfNested($text, $start) ?? strlen($text);
        }

        return self::endOfBare($text, $start, ",}])\r\n");
    }

    /** The trailing space is not part of the value: `Login { Password = s3 }`. */
    private static function endOfBare(string $text, int $start, string $stop): int
    {
        return $start + strlen(rtrim(substr($text, $start, strcspn($text, $stop, $start)), ' '));
    }

    /** The character before the name at `$at`, or the one before that when it is a space. */
    private static function beforeBlank(string $text, int $at): string
    {
        $near = substr($text, max(0, $at - 4), min($at, 4));

        return substr((string) preg_replace('/' . self::BLANK . '\z/', '', $near), -1);
    }

    private static function opens(string $char): bool
    {
        return $char !== '' && str_contains(self::OPENING, $char);
    }

    /** After the same quote, with the same number of backslashes before it, or `null` if it does not come. */
    public static function endOfQuoted(string $text, int $start, string $mark): ?int
    {
        $at = $start;
        while (($found = strpos($text, $mark[-1], $at)) !== false) {
            $slashes = $found;
            while ($slashes > $at && $text[$slashes - 1] === '\\') {
                $slashes--;
            }
            if ($found - $slashes === strlen($mark) - 1) {
                return $found + 1;
            }
            $at = $found + 1;
        }

        return null;
    }

    /** After the pair that closes the list or object opened at `$start`, or `null` if it does not close. */
    public static function endOfNested(string $text, int $start): ?int
    {
        $depth = 0;
        $at = $start;
        while ($at !== null && preg_match(self::NESTED, $text, $m, PREG_OFFSET_CAPTURE | PREG_UNMATCHED_AS_NULL, $at) === 1) {
            $at = $m[0][1] + strlen((string) $m[0][0]);
            if (isset($m[1][0])) {
                $depth++;
            } elseif (isset($m[2][0])) {
                if (--$depth === 0) {
                    return $at;
                }
            } else {
                $at = self::endOfQuoted($text, $at, (string) $m[0][0]);
            }
        }

        return null;
    }
}
