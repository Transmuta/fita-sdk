<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * A rule that takes whole pieces out of a text, before the ones that look for a statement and for what a driver says
 * around it: a piece may have the very words that tell the others what the text is. `insert … values ('ana', 'command
 * {') - duplicate key`, read after the cut, is no longer a statement.
 *
 * So the others read the text twice, as it came and without the pieces, and only what both of them leave stays. It is so
 * for any rule, and none of them has to know the others.
 *
 * @internal
 */
final class Edits
{
    /**
     * What `$others` leave of the text and of the text without the pieces that `$rule` takes. They are told whether it
     * took any: a text with a database's log in it is not only the app's.
     *
     * @param \Closure(string): list<Edit> $rule
     * @param \Closure(string, bool): string $others
     */
    public static function keepBoth(string $text, \Closure $rule, \Closure $others): string
    {
        $edits = $rule($text);
        if ($edits === []) {
            return $others($text, false);
        }
        $without = '';
        $done = 0;
        // where each edit ends in the text without the pieces
        $ends = [];
        foreach ($edits as $edit) {
            $without .= substr($text, $done, $edit->from - $done) . $edit->instead;
            $ends[] = strlen($without);
            $done = $edit->to;
        }
        $without .= substr($text, $done);

        $read = $others($text, true);
        $readWithout = $others($without, true);
        if ($read === $text) {
            return $readWithout;
        }
        $spans = self::spansOf($text, $read);
        $spansWithout = self::spansOf($without, $readWithout);
        if ($spans === null || $spansWithout === null) {
            $plain = self::plainOf($text);

            return $plain === null ? Redact::REDACTED : self::keepBoth($plain, $rule, $others);
        }
        $more = self::moved($spans, $edits, $ends);

        return self::areIn($more, $spansWithout) ? $readWithout : self::withoutSpans($without, [...$spansWithout, ...$more]);
    }

    /**
     * What any of the readings hides. `$read` gives, for each one, the text it read and what it left of it: that text is
     * the one that came, or one of the same size, with some words blank.
     *
     * @param \Closure(string): list<array{string, string}> $read
     */
    public static function hideAny(string $text, \Closure $read): string
    {
        $all = [];
        foreach ($read($text) as [$own, $left]) {
            $spans = self::spansOf($own, $left);
            if ($spans === null) {
                $plain = self::plainOf($text);

                return $plain === null ? Redact::REDACTED : self::hideAny($plain, $read);
            }
            array_push($all, ...$spans);
        }

        return self::withoutSpans($text, $all);
    }

    /** The text with an `x` in the place of each byte that a rule hid of it. */
    public static function blankHidden(string $text, string $left): string
    {
        // the marks the text came with are not of the rule
        foreach ($left === $text ? [] : self::spansOf($text, $left) ?? [] as [$from, $to]) {
            $text = substr_replace($text, str_repeat('x', $to - $from), $from, $to - $from);
        }

        return $text;
    }

    /**
     * The text without its colours, for a reading that took them out, as the one of a query's log does. `null` when it had
     * none, or when it still has one: one inside another leaves a new one, and taking them out one by one could take
     * forever.
     */
    private static function plainOf(string $text): ?string
    {
        $plain = QueryLog::withoutColors($text);

        return $plain === null || $plain === $text || QueryLog::withoutColors($plain) !== $plain ? null : $plain;
    }

    /**
     * Which pieces of the text are not in `$hidden`, where each one became the mark; `null` when it is of another text.
     *
     * @return list<array{int, int}>|null
     */
    private static function spansOf(string $text, string $hidden): ?array
    {
        $kept = explode(Redact::REDACTED, $hidden);
        $last = array_pop($kept);
        $spans = [];
        $at = 0;
        foreach ($kept as $i => $piece) {
            $found = strpos($text, $piece, $at);
            if ($found === false || ($i === 0 && $found > 0)) {
                return null;
            }
            if ($i > 0) {
                $spans[] = [$at, $found];
            }
            $at = $found + strlen($piece);
        }
        $end = strlen($text) - strlen($last);
        if ($end < $at || !str_ends_with($text, $last) || ($kept === [] && $end > 0)) {
            return null;
        }
        if ($kept !== []) {
            $spans[] = [$at, $end];
        }

        return $spans;
    }

    /**
     * The pieces of the text where they are in the text without the edits, but for what is inside one of them.
     *
     * @param list<array{int, int}> $spans
     * @param list<Edit> $edits
     * @param list<int> $ends
     * @return list<array{int, int}>
     */
    private static function moved(array $spans, array $edits, array $ends): array
    {
        $out = [];
        $next = 0;
        // how further on a place after the edits already seen is
        $by = 0;
        foreach ($spans as [$from, $to]) {
            $at = $from;
            for (; isset($edits[$next]) && $edits[$next]->from < $to; $next++) {
                $edit = $edits[$next];
                if ($edit->from > $at) {
                    $out[] = [$at + $by, $edit->from + $by];
                }
                if ($edit->to > $to) {
                    $at = $to;
                    break;
                }
                $by = $ends[$next] - $edit->to;
                $at = $edit->isWhole && $from >= $edit->from && $from < $edit->to ? $to : max($at, $edit->to);
            }
            if ($to > $at) {
                $out[] = [$at + $by, $to + $by];
            }
        }

        return $out;
    }

    /**
     * Is each of the spans inside one of the others? Both are in order.
     *
     * @param list<array{int, int}> $spans
     * @param list<array{int, int}> $others
     */
    private static function areIn(array $spans, array $others): bool
    {
        $i = 0;
        foreach ($spans as [$from, $to]) {
            while (isset($others[$i]) && $others[$i][1] < $to) {
                $i++;
            }
            if (!isset($others[$i]) || $others[$i][0] > $from) {
                return false;
            }
        }

        return true;
    }

    /**
     * The text with the mark in the place of the spans.
     *
     * @param list<array{int, int}> $spans
     */
    private static function withoutSpans(string $text, array $spans): string
    {
        usort($spans, static fn (array $a, array $b): int => $a[0] <=> $b[0]);
        $out = '';
        $end = 0;
        foreach ($spans as [$from, $to]) {
            if ($from > $end || $out === '') {
                $out .= substr($text, $end, $from - $end) . Redact::REDACTED;
            }
            $end = max($end, $to);
        }

        return $out . substr($text, $end);
    }
}
