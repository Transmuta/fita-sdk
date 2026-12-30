<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * A text on its way out without the values written in its statements: whoever finds a statement (`DriverStatement`,
 * `QueryLog`) says where it starts and ends, and here each value in it becomes `[redacted]`, always going forward.
 *
 * @internal
 */
final class StatementValues
{
    /** A number, with the letters stuck to it and the exponent's sign. */
    private const A_NUMBER = '(?:0[xX][\w.]*+|\.?\d(?:[\w.]*[eE][+-]\d++|[\w.]*+))';
    private const NUMBER = '/\G' . self::A_NUMBER . '/';

    /**
     * The pieces of a statement: what opens a value, a placeholder, a number, and the words, whose digits stay. The
     * words that say nothing are skipped before. An unusual space ends a word as any other.
     */
    private const PIECE = '/[\'"[\]{]|\\\\[nrt]|\$(?:[A-Za-z_\x80-\xFF][\w\x80-\xFF]*+)?\$|[$?:]\d++|#?(' . self::A_NUMBER . ')'
        . '|' . StatementStart::UNUSUAL . '++|[A-Za-z_$@#\x80-\xFF](?:[\w$@#]++|(?!' . StatementStart::UNUSUAL . ')[\x80-\xFF])*+(?:\.\d\w*+)?/';

    /**
     * The list or the object with the parameters, after a space: `[["email", "ana"]]`, `["ana", 7]`,
     * `{"bindings": […]}`. A name of SQL Server is between brackets too, and starts with a letter: `from [users]`.
     */
    private const PARAMETERS = '/\G(?:\[(?=' . StatementStart::SPACE . '{0,20}(?:\\\\?["\'`]|[\d[{(<~%#-]|(?:nil|null|none|true|false)\b))'
        . '|\{(?=' . StatementStart::SPACE . '{0,20}\\\\?["\']))/i';

    /** What a mobile app writes before the list, whose values may have no quotes: `… = ? args: [ana, 41]`. */
    private const LABEL = '/[^\w](?:args|bindArgs|arguments|params|parameters|bindings)' . StatementStart::SPACE . '{0,2}(?::|=>?)?' . StatementStart::SPACE . '{0,2}\z/i';

    /** How long a query took. */
    private const TOOK = '/\G\d++(?:\.\d++)?(?:ms|(?:[un]|\xC2\xB5|\xCE\xBC)?s)(?![\w\x80-\xFF])/';

    private const AFTER_ESCAPE = '/(?:\A|[^\w$])escape(?:' . StatementStart::SPACE . '|\\\\[nrt]){0,20}\z/i';

    /** What comes before the name of a table. */
    private const TABLE_AT = '/' . StatementStart::PIECES . '\b(?:from|into|update|join|table)' . StatementStart::GAP . '/i';
    private const UPDATED = '/' . StatementStart::PIECES . '\G' . StatementStart::UPDATE . '/i';

    private string $out = '';

    /** How much of the text is already in `$out`. */
    private int $done = 0;

    /** Does the statement end at the bracket that closes it? */
    private bool $bracket = false;

    /** Where a value that never closes ends, when it is before that. */
    private int $stop = -1;

    /** Is what is between double quotes a text, in the statement being read? */
    private bool $areTexts = false;

    /** Where the name of the next table is, and the end of the text without one. */
    private int $table = -1;

    /** What comes before that name. */
    private string $quote = '';

    /** Where the next mark of a parameter is. */
    private int $mark = -1;

    /**
     * @param bool $mysql what is between double quotes is a text, and never a name
     * @param bool $inSingle the statement itself is between single quotes, as a `var_export` writes it: its own are `\'`
     */
    public function __construct(private readonly string $text, private readonly bool $mysql, private bool $inSingle = false) {}

    /** The next statement is, or is not, between single quotes. */
    public function setInSingle(bool $inSingle): void
    {
        $this->inSingle = $inSingle;
    }

    /** The end of the number at `$at`: `1.5`, `0xFF`, `1e-5`. */
    public static function numberEnd(string $text, int $at): int
    {
        return preg_match(self::NUMBER, $text, $m, 0, $at) === 1 ? $at + strlen($m[0]) : strlen($text);
    }

    /** `like '%a%' escape '\'`: right after that word, the backslash is the whole value, and escapes no quote. */
    public static function isEscapeMark(string $text, int $from, string $quote): bool
    {
        return ($text[$from] ?? '') === '\\' && ($text[$from + 1] ?? '') === $quote && ($text[$from + 2] ?? '') !== $quote
            && preg_match(self::AFTER_ESCAPE, substr($text, max(0, $from - 100), min($from - 1, 99))) === 1;
    }

    /** The same as `hideIn`, for a statement that ends at `$to`, where what the driver said starts. */
    public function hideBefore(int $at, int $to): int
    {
        $this->stop = $to;

        return $this->hideIn($at, $to);
    }

    /** The same, for a statement that ends at the bracket that closes the one it is in. */
    public function hideInBracket(int $at): int
    {
        $this->bracket = true;

        return $this->hideIn($at, strlen($this->text));
    }

    /**
     * Hides the values that start from `$at` to `$to`, and says where it stopped. The log of a query (`$log`) has its
     * parameters written after it, and how long it took, which stays. `$texts` is for an ORM that writes its values
     * between double quotes, unless its names are, and `$start`, where the statement starts when it is before `$at`.
     */
    public function hideIn(int $at, int $to, bool $log = false, bool $texts = false, ?int $start = null): int
    {
        $text = $this->text;
        $name = $this->mysql ? '' : $this->beforeTable($start ?? $at, $to);
        $this->areTexts = $this->mysql || $name === '`' || ($texts && $name !== '"');
        $from = $at;
        $depth = 1;
        while ($at < $to && ($found = preg_match(self::PIECE, $text, $m, PREG_OFFSET_CAPTURE, $at)) !== 0) {
            if ($found === false) {
                // a search that failed halfway does not let through what it did not look at
                return $this->cover($at, $to);
            }
            [$piece, $next] = $m[0];
            if ($next >= $to) {
                break;
            }
            $at = $next;
            $end = $at + strlen($piece);
            if (isset($m[1])) {
                if (!$log || preg_match(self::TOOK, $text, $took, 0, $m[1][1]) !== 1) {
                    $this->cover($m[1][1], $end);
                }
            } elseif ($log && ($piece === '[' || $piece === '{') && ($this->opensParameters($at) || ($piece === '[' && $this->isLabelled($start ?? $from, $at)))) {
                $end = $this->hideParameters($end);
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
                if ($at > $from && DriverStatement::inWord($text[$at - 1])) { // `a[1:3]`
                    $end = $this->cover($at + 1, self::numberEnd($text, $at + 1));
                }
            }
            $at = $end;
        }

        return max($to, $at);
    }

    /** Hides everything from `$from` to `$to`, and gives back `$to`. */
    public function cover(int $from, int $to): int
    {
        // what looks like parameters may go further than the statement they are in
        $from = max($from, $this->done);
        if ($to > $from) {
            $this->out .= substr($this->text, $this->done, $from - $this->done) . Redact::REDACTED;
            $this->done = $to;
        }

        return $to;
    }

    /** The whole text, without what was hidden. */
    public function end(): string
    {
        return $this->done === 0 ? $this->text : $this->out . substr($this->text, $this->done);
    }

    private function opensParameters(int $at): bool
    {
        return StatementStart::isAfterSpace($this->text, $at) && preg_match(self::PARAMETERS, $this->text, $m, 0, $at) === 1;
    }

    /** Does the bracket open the list a mobile app writes after a query that waits for its parameters (`LABEL`)? */
    private function isLabelled(int $start, int $at): bool
    {
        $before = max($start, $at - 40);
        if (preg_match(self::LABEL, substr($this->text, $before, $at - $before)) !== 1) {
            return false;
        }
        if ($this->mark < $start) {
            $this->mark = preg_match(QueryLog::PLACEHOLDER, $this->text, $m, PREG_OFFSET_CAPTURE, $start) === 1 ? $m[0][1] : strlen($this->text);
        }

        return $this->mark < $at;
    }

    /**
     * Hides the parameters that open right before `$from`, up to what closes the last of them in the line, or in the
     * text when they are in more than one. Past the end of the statement too: what looks like one may be in a parameter.
     */
    private function hideParameters(int $from): int
    {
        $text = $this->text;
        $line = preg_match('/\G' . StatementStart::SPACE . '/', $text, $m, 0, $from) === 1 ? false : strpos($text, "\n", $from);
        $line = $line === false ? strlen($text) : $line;
        $at = strrpos(substr($text, $from, $line - $from), $text[$from - 1] === '[' ? ']' : '}');

        return min($this->cover($from, $at === false ? $line : $from + $at) + 1, strlen($text));
    }

    /** Hides the value of the quote at `$open`, and says what comes after it. */
    private function value(int $open): int
    {
        $text = $this->text;
        $size = strlen($text);
        $from = $open + 1;
        $quote = $text[$open];
        $isText = $quote === "'" || $this->areTexts;
        $escaped = ($quote === '"' || $this->inSingle) && $open > 0 && $text[$open - 1] === '\\';
        if ($isText && $escaped) {
            // in a JSON, a quote of the value has more backslashes than the one that ends it
            $mark = strlen(rtrim(substr($text, max(0, $open - 100), min($open, 100)), '\\'));
            $mark = str_repeat('\\', min($open, 100) - $mark) . $quote;
            $past = Objects::endOfQuoted($text, $from, $mark);
            $end = $past === null ? $size : $past - strlen($mark);
        } elseif ($isText) {
            $end = self::textEnd($text, $from, $quote);
        } else {
            $end = strpos($text, $escaped ? '\"' : '"', $from);
            $end = $end === false ? $size : $end;
            while ($escaped && $end < $size && $end > $from && $text[$end - 1] === '\\') {
                $end--;
            }
        }
        if ($end === $size) {
            // the quote that ends a `var_export`, with nothing after it
            if (preg_match('/[\w\x80-\xFF]/', $text, $m, 0, $from) !== 1) {
                return $end;
            }
            $end = $this->unclosed($from);
        }
        if ($isText || !DriverStatement::isName(substr($text, $from, $end - $from))) {
            $this->cover($from, $end);
        }
        $end += $escaped ? strspn($text, '\\', $end) : 0;

        return ($text[$end] ?? '') === $quote ? $end + 1 : $end;
    }

    /** What comes before the name of the first table of the statement at `$from`: a quote, or something else. */
    private function beforeTable(int $from, int $to): string
    {
        if ($this->table < $from) {
            $found = preg_match(self::TABLE_AT, $this->text, $m, PREG_OFFSET_CAPTURE, min($from, strlen($this->text)));
            $this->table = $found === 1 ? $m[0][1] : strlen($this->text);
            $end = $found === 1 ? $this->table + strlen($m[0][0]) : $this->table;
            $this->quote = $this->quoteAt($end);
            if ($found === 1 && preg_match(self::UPDATED, $this->text, $m, 0, $this->table) === 1 && $this->quoteAt($this->table + strlen($m[0])) === '`') {
                $this->quote = '`';
            }
        }

        return $this->table < $to ? $this->quote : '';
    }

    /** The character there, or the one after a backslash. */
    private function quoteAt(int $at): string
    {
        return $this->text[$at + (($this->text[$at] ?? '') === '\\' ? 1 : 0)] ?? '';
    }

    /** Is the name of the query's first table between `$quote`? */
    public static function hasTableIn(string $text, string $quote): bool
    {
        return str_contains($text, $quote) && (new self($text, false))->beforeTable(0, strlen($text)) === $quote;
    }

    /** Where a value that never closes ends. */
    private function unclosed(int $from): int
    {
        if ($this->bracket) {
            return self::lastBracket($this->text, $from);
        }

        return $from <= $this->stop ? $this->stop : strlen($this->text);
    }

    /** The end of a value between quotes: two of them and `\'` are part of it. */
    private static function textEnd(string $text, int $at, string $quote): int
    {
        if (self::isEscapeMark($text, $at, $quote)) {
            return $at + 1;
        }
        $size = strlen($text);
        while ($at < $size && ($at += strcspn($text, '\\' . $quote, $at)) < $size) {
            if ($text[$at] === '\\' || ($text[$at + 1] ?? '') === $quote) {
                $at += 2;
            } elseif (DriverStatement::closes($text, $at)) {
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
