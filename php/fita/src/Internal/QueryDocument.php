<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * A document of MongoDB, or of another database like it, without the values in it: the names of the fields stay, with
 * the command and its collection. It is how a span's query (`fita-sh/fita-tracing`) and the log of MongoDB's own drivers
 * (`CommandLog`) are read.
 *
 * @internal
 */
final class QueryDocument
{
    /** When a query stops being read: the longest text the SDK sends, 32,768 characters of up to 4 bytes. */
    public const MAX_OUT = 4 * 32 * 1024;

    /** A piece of a word. An unusual space ends one, as any other. */
    public const IN_WORD = '(?:[\w$@#]++|(?!' . StatementStart::UNUSUAL . ')[\x80-\xFF])';

    private const WORD = '/\G' . self::IN_WORD . '++/';

    private const SPACE = StatementStart::SPACE;

    /** What is not a value for sure in a document. */
    private const STAYS = '/\G(?:[^\w"\'.$@#\x80-\xFF-]++|' . StatementStart::UNUSUAL . ')++/';

    /** What comes before the first field: what opens the document, and numbers. */
    private const OPENING = '/\A(?:' . self::SPACE . '|[{[]|(?:-(?=\d))?+(?:0[xX][\w.]*+|\.?\d(?:[\w.]*[eE][+-]\d++|[\w.]*+)))*+/';

    /**
     * The document without its values. The first field of a command of MongoDB (`$isCommand`) has the name of the
     * collection, which stays too. `$operation` is the command's name, when somebody says it.
     */
    public static function hide(string $text, bool $isCommand = false, string $operation = ''): string
    {
        $first = $isCommand && preg_match(self::OPENING, $text, $m) === 1 ? strlen($m[0]) : -1;

        return self::rewrite($text, self::STAYS, static fn (string $text, int $at): array => self::piece($text, $at, $at === $first, $operation));
    }

    /**
     * The text with each piece as `$read` says: where it ends and, when it isn't to stay, what goes in its place. What
     * `$stays` matches is skipped before, and its group is a value.
     *
     * @param \Closure(string, int): array{int, ?string} $read
     */
    public static function rewrite(string $text, string $stays, \Closure $read): string
    {
        $out = '';
        $done = $at = 0;
        $size = strlen($text);
        while ($at < $size && strlen($out) + $at - $done <= self::MAX_OUT) {
            if (preg_match($stays, $text, $m, 0, $at) === 1 && $m[0] !== '') {
                $at += strlen($m[0]);
                if (isset($m[1])) {
                    $out .= substr($text, $done, $at - strlen($m[1]) - $done) . '?';
                    $done = $at;
                }
                continue;
            }
            [$end, $instead] = $read($text, $at);
            if ($instead !== null) {
                $out .= substr($text, $done, $at - $done) . $instead;
                $done = $end;
            }
            $at = $end;
        }

        return $done === 0 ? $text : $out . substr($text, $done, self::MAX_OUT + 4);
    }

    /**
     * A document, in JSON or almost: each text and each number goes, and the names of the fields stay. After a command of
     * MongoDB, the name of its collection too.
     *
     * @return array{int, ?string}
     */
    private static function piece(string $text, int $at, bool $isCommand, string $operation): array
    {
        $size = strlen($text);
        $c = $text[$at];
        if ($c === '"' || $c === "'") {
            $end = $at + 1;
            while (($end += strcspn($text, '\\' . $c, min($end, $size))) < $size && $text[$end] === '\\') {
                $end += 2;
            }
            if ($end >= $size) {
                return [$size, '"?"'];
            }
            $field = substr($text, $at + 1, $end - $at - 1);
            $end++;
            if (preg_match('/\G' . self::SPACE . '*+:/', $text, $m, 0, $end) !== 1 || !DriverStatement::isName($field)) {
                return [$end, '"?"'];
            }
            if (!$isCommand || ($operation !== '' && $operation !== $field)) {
                return [$end, null];
            }
            if ($operation !== '' && !MongoCommands::isOne($field)) {
                return [$end, '"?"']; // a command that isn't one is what somebody sent
            }

            return [MongoCommands::isOnCollection($field) ? self::collectionEnd($text, $end) : $end, null];
        }
        if (ctype_digit($c) || (($c === '-' || $c === '.') && ctype_digit($text[$at + 1] ?? ''))) {
            return [StatementValues::numberEnd($text, $c === '-' ? $at + 1 : $at), '"?"'];
        }

        return [max(self::wordEnd($text, $at), $at + 1), null];
    }

    /** After the value of the command that ends at `$end`, when it is the name of a collection, or `$end`. */
    private static function collectionEnd(string $text, int $end): int
    {
        if (preg_match('/\G' . self::SPACE . '*+:' . self::SPACE . '*+(["\'])/', $text, $m, 0, $end) !== 1) {
            return $end;
        }
        $from = $end + strlen($m[0]);
        $close = strpos($text, $m[1], $from);

        return $close !== false && DriverStatement::isName(substr($text, $from, $close - $from)) ? $close + 1 : $end;
    }

    /** The end of the word of a query that starts there, or the same place. */
    public static function wordEnd(string $text, int $at): int
    {
        return preg_match(self::WORD, $text, $m, 0, $at) === 1 ? $at + strlen($m[0]) : $at;
    }
}
