<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The statement a library repeats in its error, with the values the app wrote in it by hand (`statements`, in
 * `contract/driver_text.json`). The statement stays, and its values go away. How a statement starts is in
 * `StatementStart`.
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

    /** A number, with the letters stuck to it and the exponent's sign. */
    private const A_NUMBER = '(?:0[xX][\w.]*+|\.?\d(?:[\w.]*[eE][+-]\d++|[\w.]*+))';
    private const NUMBER = '/\G' . self::A_NUMBER . '/';

    /**
     * The pieces of a statement: what opens a value, a placeholder, a number, and the words, whose digits stay. The
     * words that say nothing are skipped before.
     */
    private const PIECE = '/[\'"[\]]|\\\\[nrt]|\$(?:[A-Za-z_\x80-\xFF][\w\x80-\xFF]*+)?\$|[$?:]\d++|#?(' . self::A_NUMBER . ')|[A-Za-z_$@#\x80-\xFF][\w$@#\x80-\xFF]*+(?:\.\d\w*+)?/';

    private string $out = '';

    /** How much of the text is already in `$out`. */
    private int $done = 0;

    /** Does the statement end at the bracket that closes it? */
    private bool $bracket = false;

    /** The dash after the statement, where a value that never closes ends. */
    private int $dash = -1;

    private function __construct(private readonly string $text) {}

    /** The text without the values in its statements, one kind of library at a time. */
    public static function hide(string $text): string
    {
        foreach (self::FRAMES as [$start, $ends]) {
            if (str_contains($text, $start)) {
                $text = (new self($text))->framed($start, $ends);
            }
        }
        if (str_contains($text, self::DASH)) {
            $text = (new self($text))->beforeDash();
        }

        return str_contains($text, '[') ? (new self($text))->inBrackets() : $text;
    }

    /** A statement without the values the app wrote in it by hand. */
    public static function query(string $sql): string
    {
        $own = new self($sql);
        $own->hideIn(0, strlen($sql));

        return $own->end();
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
        return !self::inWord($text[$at + 1] ?? '');
    }

    /** The end of the number at `$at`: `1.5`, `0xFF`, `1e-5`. */
    public static function numberEnd(string $text, int $at): int
    {
        return preg_match(self::NUMBER, $text, $m, 0, $at) === 1 ? $at + strlen($m[0]) : strlen($text);
    }

    /**
     * The values of the statements that start after `$start`, each up to the first of `$ends`.
     *
     * @param list<string> $ends
     */
    private function framed(string $start, array $ends): string
    {
        $text = $this->text;
        $statements = new StatementStart($text);
        $found = [];
        $i = strpos($text, $start);
        while ($i !== false) {
            $at = $i + strlen($start);
            // after a colon, only when it is a statement, or what SQLite did not understand
            if ($ends !== [] || $statements->isAt($at) || ($i >= 15 && substr_compare($text, '": syntax error', $i - 15, 15) === 0)) {
                $at = $this->hideIn($at, DriverText::seek($text, $ends, $at, $found));
            }
            $i = strpos($text, $start, $at);
        }

        return $this->end();
    }

    /** knex's `insert into … values ('ana') - duplicate key …`, anywhere in the text. */
    private function beforeDash(): string
    {
        $text = $this->text;
        $size = strlen($text);
        $statements = new StatementStart($text);
        for ($at = 0; $at < $size;) {
            $found = preg_match(self::STACK, $text, $m, PREG_OFFSET_CAPTURE, $at);
            $end = $found === 1 ? $m[0][1] : $size;
            $next = $end + 1;
            $dash = strrpos(substr($text, $at, $end - $at), self::DASH);
            if ($dash === false) {
                $at = $next;
                continue;
            }
            $this->dash = $at + $dash;
            $start = $statements->before($at, $this->dash);
            $at = $start === null ? $next : max($next, $this->hideIn($start, $this->dash));
        }

        return $this->end();
    }

    /** Spring's `SQL […]` and `bad SQL grammar […]`, and Hibernate's `[ERROR: …] [select …]`. */
    private function inBrackets(): string
    {
        $text = $this->text;
        $statements = new StatementStart($text);
        $this->bracket = true;
        $i = strpos($text, '[');
        while ($i !== false) {
            $at = $i + 1;
            $before = substr($text, max(0, $i - 14), min($i, 14));
            $opens = str_ends_with($before, 'SQL grammar ')
                || (str_ends_with($before, 'SQL ') && !str_ends_with($before, 'executing SQL '))
                || (str_ends_with($before, '] ') && $statements->isAt($at));
            $i = strpos($text, '[', $opens ? $this->hideIn($at, strlen($text)) : $at);
        }

        return $this->end();
    }

    /** Hides the values that start from `$at` to `$to`, or to the bracket that closes, and says where it stopped. */
    private function hideIn(int $at, int $to): int
    {
        $text = $this->text;
        $from = $at;
        $depth = 1;
        while ($at < $to && ($found = preg_match(self::PIECE, $text, $m, PREG_OFFSET_CAPTURE, $at)) !== 0) {
            if ($found === false) {
                // a search that failed halfway does not let through what it did not look at
                return $this->cover($at, $to);
            }
            [$piece, $at] = $m[0];
            if ($at >= $to) {
                break;
            }
            $end = $at + strlen($piece);
            if (isset($m[1])) {
                $this->cover($m[1][1], $end);
            } elseif ($piece === '[') {
                $depth++;
            } elseif ($piece === ']') {
                if (--$depth === 0 && $this->bracket) {
                    return $end;
                }
            } elseif ($piece === "'" || $piece === '"') {
                $end = $this->value($at);
            } elseif ($piece[0] === '$' && $end - $at > 1 && $piece[-1] === '$') {
                // a text between two `$tag$`, which goes with its marks
                $close = strpos($text, $piece, $end);
                $end = $this->cover($at, $close === false ? $this->unclosed($end) : $close + strlen($piece));
            } elseif ($piece[0] === ':') {
                if ($at > $from && self::inWord($text[$at - 1])) { // `a[1:3]`
                    $end = $this->cover($at + 1, self::numberEnd($text, $at + 1));
                }
            }
            $at = $end;
        }

        return max($to, $this->done);
    }

    private function cover(int $from, int $to): int
    {
        $this->out .= substr($this->text, $this->done, $from - $this->done) . Redact::REDACTED;

        return $this->done = $to;
    }

    /** Hides the value of the quote at `$open`, and says what comes after it. */
    private function value(int $open): int
    {
        $text = $this->text;
        $size = strlen($text);
        $from = $open + 1;
        $single = $text[$open] === "'";
        if ($single) {
            $end = self::singleEnd($text, $from);
        } else {
            $end = strpos($text, $open > 0 && $text[$open - 1] === '\\' ? '\"' : '"', $from);
            $end = $end === false ? $size : $end;
        }
        if ($end === $size) {
            // the quote that ends a `var_export`, with nothing after it
            if (preg_match('/[\w\x80-\xFF]/', $text, $m, 0, $from) !== 1) {
                return $end;
            }
            $end = $this->unclosed($from);
        }
        if ($end > $from && ($single || !self::isName(substr($text, $from, $end - $from)))) {
            $this->cover($from, $end);
        }
        if (($text[$end] ?? '') === '\\' && ($text[$end + 1] ?? '') === '"') {
            $end++;
        }

        return ($text[$end] ?? '') === $text[$open] ? $end + 1 : $end;
    }

    /** Where a value that never closes ends. */
    private function unclosed(int $from): int
    {
        if ($this->bracket) {
            return self::lastBracket($this->text, $from);
        }

        return $from <= $this->dash ? $this->dash : strlen($this->text);
    }

    private function end(): string
    {
        return $this->done === 0 ? $this->text : $this->out . substr($this->text, $this->done);
    }

    /** The end of a value between single quotes: `''` and `\'` are part of it. */
    private static function singleEnd(string $text, int $at): int
    {
        $size = strlen($text);
        while ($at < $size && ($at += strcspn($text, "\\'", $at)) < $size) {
            if ($text[$at] === '\\' || ($text[$at + 1] ?? '') === "'") {
                $at += 2;
            } elseif (self::closes($text, $at)) {
                return $at;
            } else {
                $at++;
            }
        }

        return $size;
    }

    /** For a quote that never closes: the statement goes up to the last bracket, and what the database said stays. */
    private static function lastBracket(string $text, int $from): int
    {
        // in a text that was cut, the bracket may be the value's
        if (str_ends_with($text, '…')) {
            return strlen($text);
        }
        $at = strrpos($text, ']; ', $from);
        $at = $at === false ? strrpos($text, ']', $from) : $at;
        $hidden = substr_compare($text, Redact::REDACTED, $from, strlen(Redact::REDACTED)) === 0 && $at === $from + strlen(Redact::REDACTED) - 1;

        return $at === false || $hidden ? strlen($text) : $at;
    }
}
