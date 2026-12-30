<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The statement a library repeats in its error, with the values the app wrote in it by hand (`statements`, in
 * `contract/driver_text.json`). The statement stays, and its values go away. How a statement starts is in
 * `StatementStart`, and what in it is a value, in `StatementValues`.
 *
 * @internal
 */
final class DriverStatement
{
    /** What comes before a statement, and what may come after it. */
    private const FRAMES = [
        ['[SQL: ', ["]\n", ']\n']], // SQLAlchemy
        ['Failed query: ', ["\nparams: ", '\nparams: ']], // Drizzle
        ['### SQL: ', ["\n###", '\n###']], // MyBatis
        [":\n", []], // Ruby's sqlite3
        [':\n', []],
    ];

    /** What knex writes between the statement and what the driver said. */
    private const DASH = ' - ';

    /** The first line of the stack, or another one: what the driver said ends before it. */
    private const STACK = '/(?:\n|\\\\n)' . StatementStart::SPACE . '{1,20}at /';

    /** The text without the values in its statements, one kind of library at a time. */
    public static function hide(string $text, bool $mysql = false, ?Sequence $order = null): string
    {
        foreach (self::FRAMES as [$start, $ends]) {
            if (str_contains($text, $start)) {
                $text = self::framed($text, $start, $ends, $mysql, $order);
            }
        }
        if (str_contains($text, self::DASH) || (str_contains($text, ': ') && preg_match(StatementStart::SAID, $text) !== 0)) {
            $text = self::beforeError($text, $mysql, $order);
        }

        return str_contains($text, '[') ? self::inBrackets($text, $mysql, $order) : $text;
    }

    /** A statement, or a piece of one, without the values the app wrote in it by hand. */
    public static function query(string $sql, bool $mysql = false): string
    {
        $values = new StatementValues($sql, $mysql);
        $values->hideIn(0, strlen($sql));

        return $values->end();
    }

    /** Is it a name, and not the value of who mixed up the quotes? */
    public static function isName(string $text): bool
    {
        return $text !== '' && strlen($text) <= 300 && preg_match('/\A[\w.$ -]+\z/', $text) === 1;
    }

    /** Is the character part of a word: a letter, a digit, `_` or one that isn't ASCII? */
    public static function inWord(string $c): bool
    {
        return $c !== '' && ($c >= "\x80" || $c === '_' || ctype_alnum($c));
    }

    /** Does the quote at `$at` close the value? Right before a letter it is part of it: `'O'Brien'`, which nobody escaped. */
    public static function closes(string $text, int $at): bool
    {
        $next = $text[$at + 1] ?? '';

        return !self::inWord($next) || ($next >= "\x80" && preg_match('/\G' . StatementStart::SPACE . '/', $text, $m, 0, $at + 1) === 1);
    }

    /**
     * The values of the statements that start after `$start`, each up to the first of `$ends`.
     *
     * @param list<string> $ends
     */
    private static function framed(string $text, string $start, array $ends, bool $mysql, ?Sequence $order): string
    {
        $statements = new StatementStart($text);
        $values = new StatementValues($text, $mysql);
        $found = [];
        $order?->of($text);
        $last = 0;
        $i = strpos($text, $start);
        while ($i !== false && $order?->isBefore($last, $i) !== true) {
            $at = $i + strlen($start);
            // after a colon, only when it is a statement, or what SQLite did not understand
            if ($ends !== [] || $statements->isAt($at) || ($i >= 15 && substr_compare($text, '": syntax error', $i - 15, 15) === 0)) {
                $at = $values->hideIn($at, DriverText::seek($text, $ends, $at, $found));
            }
            $last = $at;
            $i = strpos($text, $start, $at);
        }

        return $values->end();
    }

    /**
     * knex's `insert into … values ('ana') - duplicate key …`, anywhere in the text, and the same with a colon in the
     * place of the dash when what comes after it is a database's error. The statement ends at the last such colon or, with
     * none after its start, at the last dash; with `$toLast`, at the later of the two.
     */
    public static function beforeError(string $text, bool $mysql, ?Sequence $order = null, bool $toLast = false): string
    {
        $size = strlen($text);
        $statements = new StatementStart($text);
        $values = new StatementValues($text, $mysql);
        $order?->of($text);
        for ($at = 0; $at < $size;) {
            $found = preg_match(self::STACK, $text, $m, PREG_OFFSET_CAPTURE, $at);
            $end = $found === 1 ? $m[0][1] : $size;
            $next = $end + 1;
            $dash = strrpos(substr($text, $at, $end - $at), self::DASH);
            $dash = $dash === false ? -1 : $at + $dash;
            $colon = -1;
            for ($said = $statements->next(StatementStart::SAID, $at); $said < $end; $said = $statements->next(StatementStart::SAID, $said + 1)) {
                $colon = $said;
            }
            $last = max($dash, $colon);
            $start = $last < 0 ? $size : $statements->before($at, $last);
            $stop = $toLast || $colon <= $start ? $last : $colon;
            if ($start < $stop && $order?->isBefore($at, $start) === true) {
                break;
            }
            $at = $start < $stop ? max($next, $values->hideBefore($start, $stop)) : $next;
        }

        return $values->end();
    }

    /** Spring's `SQL […]` and `bad SQL grammar […]`, and Hibernate's `[ERROR: …] [select …]`. */
    private static function inBrackets(string $text, bool $mysql, ?Sequence $order): string
    {
        $statements = new StatementStart($text);
        $values = new StatementValues($text, $mysql);
        $order?->of($text);
        $last = 0;
        $i = strpos($text, '[');
        while ($i !== false) {
            $at = $i + 1;
            $before = substr($text, max(0, $i - 14), min($i, 14));
            $opens = str_ends_with($before, 'SQL grammar ')
                || (str_ends_with($before, 'SQL ') && !str_ends_with($before, 'executing SQL '))
                || (str_ends_with($before, '] ') && $statements->isAt($at));
            if ($opens) {
                if ($order?->isBefore($last, $i) === true) {
                    break;
                }
                $at = $last = $values->hideInBracket($at);
            }
            $i = strpos($text, '[', $at);
        }

        return $values->end();
    }
}
