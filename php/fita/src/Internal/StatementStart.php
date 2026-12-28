<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * Where the statements of one text start. The first word is not enough: "select a plan" and "update the app" are not
 * one.
 *
 * What a statement has after anything on the same line (`set a =`, a `from`) is looked for only forward, and what was
 * found is not looked for again: the text can have the same beginning thousands of times. A search that failed halfway
 * counts as a statement, to not let through what it did not look at.
 *
 * @internal
 */
final class StatementStart
{
    /** Unicode's spaces too. */
    public const SPACE = '(?:\s|\xC2\xA0|\xE1\x9A\x80|\xE2\x80[\x80-\x8A\xA8\xA9\xAF]|\xE2\x81\x9F|\xE3\x80\x80|\xEF\xBB\xBF)';

    // a space, or one written out, as in a `var_export`
    private const ONE = '(?:' . self::SPACE . '|\\\\[nrt])';
    private const GAP = '(?&one){1,20}';
    private const MAYBE = '(?&one){0,20}';

    /**
     * The pieces the expressions repeat, by name: written out each time, they would go over PCRE's limit. A character is
     * its first byte and those that continue it. `any` is one that isn't a space; `column`, one of the column of an
     * `update`; `inside`, one between parentheses; and `table`, a piece of `"public"."full name"`, users,
     * `shop`.`users` or [users], whose quotes have `d`, `b` and `s` in them.
     */
    private const PIECES = '(?(DEFINE)(?<one>' . self::ONE . ')'
        . '(?<any>(?!' . self::SPACE . ')[^\x80-\xBF][\x80-\xBF]*+)(?<column>(?!=)(?&any))(?<inside>[^()\x80-\xBF][\x80-\xBF]*+)'
        . '(?<d>[^"\n\x80-\xBF][\x80-\xBF]*+)(?<b>[^`\n\x80-\xBF][\x80-\xBF]*+)(?<s>[^\]\n\x80-\xBF][\x80-\xBF]*+)'
        . '(?<table>"(?&d){1,100}+"|`(?&b){1,100}+`|\[(?&s){1,100}+\]|(?!["`(\[])(?&any)))';

    private const TABLE = '(?&table){1,300}';

    private const ALIAS = '(?:' . self::GAP . '(?:as' . self::GAP . ')?\w{1,60})?';

    /** The groups are the statements with something more to look for. */
    private const STATEMENT = '/' . self::PIECES . '\G' . self::MAYBE . '(?:'
        . '(?:insert(?:' . self::GAP . '\w{1,20}){0,3}|replace)' . self::GAP . 'into' . self::GAP . self::TABLE . self::MAYBE . '(?:\(|(?:as|values|select|with|default|set|overriding)\b)'
        . '|merge' . self::GAP . 'into' . self::GAP . self::TABLE . self::ALIAS . self::GAP . 'using\b'
        . '|delete' . self::GAP . 'from' . self::GAP . self::TABLE . self::ALIAS . self::GAP . '(?:where|using|order|limit|returning)\b'
        . '|with' . self::GAP . '(?:recursive' . self::GAP . ')?' . self::TABLE . self::MAYBE . '(?:\((?&inside){1,1000}+\)' . self::MAYBE . ')?as' . self::MAYBE
        . '(?:(?:not' . self::GAP . ')?materialized' . self::MAYBE . ')?\('
        . '|call' . self::GAP . '[\w.]{1,300}+\('
        . '|(?<set>update)(?=(?&one))'
        . '|(?<word>(?:create|alter)' . self::GAP . '(?:user|role))(?=(?&one))'
        . '|(?<select>select)(?=(?&one))'
        . ')/i';

    /** What comes in an `update` and in a `create user`, after something on the same line. */
    private const LATER = [
        'set' => '/' . self::PIECES . self::GAP . 'set' . self::GAP . '(?&column){1,300}' . self::MAYBE . '=/i',
        'word' => '/(?:password|identified)\b/i',
    ];

    /** What a `select` starts with when it reads from no table: a literal, a function or an operation. */
    private const SELECTED = '/' . self::PIECES . '\G' . self::GAP . '(?:'
        . '\\\\?[\'"$]'
        . '|\(' . self::MAYBE . '(?:[\'"\d(]|select\b)'
        . '|\d[\w.]{0,300}+(?:' . self::MAYBE . '(?:[,)]|::)|' . self::GAP . '(?:as\b|[-+*\/%]' . self::GAP . '[\'"\d]))'
        . '|[\w.]{1,300}+(?:' . self::MAYBE . '(?:[,(=<>|]|!=|::)|' . self::GAP . '[+*\/%~]' . self::GAP . ')'
        . ')/i';

    private const FROM = '/' . self::PIECES . '(?&one)from' . self::GAP . '["`[(\\\\A-Za-z_\x80-\xFF]/i';

    private const FIRST_WORD = '/(?:insert|replace|merge|update|delete|with|call|create|alter|select)(?=' . self::ONE . ')/i';

    /** @var array<string, int> where the next of each pattern is, or the end of the text */
    private array $next = [];

    /** @var array{int, string}|null the next dash with a database's word that there is a statement before it, and the word */
    private ?array $near = null;

    /** @var array<string, int> */
    private array $found = [];

    public function __construct(private readonly string $text) {}

    /** Does a statement start at `$at`? The table of a `select` comes `$before` what follows the statement. */
    public function isAt(int $at, int $before = PHP_INT_MAX): bool
    {
        $found = preg_match(self::STATEMENT, $this->text, $m, 0, $at);
        if ($found !== 1) {
            return $found === false;
        }
        $from = $at + strlen($m[0]);
        if (($m['select'] ?? '') !== '') {
            return preg_match(self::SELECTED, $this->text, $m, 0, $from) !== 0 || $this->next(self::FROM, $from) < min($before, strlen($this->text));
        }
        if (($m['set'] ?? '') === '' && ($m['word'] ?? '') === '') {
            return true;
        }
        $later = self::LATER[$m['set'] !== '' ? 'set' : 'word'];
        for ($i = 0; $i < 20 && preg_match('/\G' . self::ONE . '/', $this->text, $m, 0, $from) === 1; $i++) {
            $from += strlen($m[0]);
            if ($this->follows($later, $from)) {
                return true;
            }
        }

        return false;
    }

    /** Is `$pattern` after up to 300 characters of the same line, and at least one? */
    private function follows(string $pattern, int $from): bool
    {
        $size = strlen($this->text);
        if ($from >= $size) {
            return false;
        }
        $least = $from + 1 + strspn($this->text, self::continuing(), $from + 1);
        $at = $this->next($pattern, $least);
        $between = $at < $size && $at - $from <= 1200 ? substr($this->text, $from, $at - $from) : "\n";

        return !str_contains($between, "\n") && DriverText::atMost($between, 300);
    }

    /** The bytes that continue a character. */
    private static function continuing(): string
    {
        static $bytes = null;

        return $bytes ??= implode('', array_map(chr(...), range(0x80, 0xBF)));
    }

    private function next(string $pattern, int $from): int
    {
        if (($this->next[$pattern] ?? -1) < $from) {
            $found = preg_match($pattern, $this->text, $m, PREG_OFFSET_CAPTURE, min($from, strlen($this->text)));
            $this->next[$pattern] = $found === 1 ? $m[0][1] : ($found === 0 ? strlen($this->text) : $from);
        }

        return $this->next[$pattern];
    }

    /** Where the statement between `$at` and the dash at `$dash` starts, or `null`. */
    public function before(int $at, int $dash): ?int
    {
        $near = $this->near($at);
        // with the database's word that it is a statement, its first word is enough, or the wrong one
        $isSure = $near[0] <= $dash;
        $start = $isSure ? $this->wholeWord($at, $near[0], $near[1]) ?? $dash : $dash;
        for ($first = $this->next(self::FIRST_WORD, $at); $first < $start; $first = $this->next(self::FIRST_WORD, $first + 1)) {
            if ($this->startsWord($first) && ($isSure || $this->isAt($first, $dash))) {
                $start = $first;
            }
        }

        return $start < $dash ? $start : null;
    }

    /**
     * The next dash followed by what a database says of a statement it did not understand, which it repeats from the
     * word that is wrong: `near "selec": syntax error`.
     *
     * @return array{int, string}
     */
    private function near(int $from): array
    {
        if ($this->near !== null && $this->near[0] >= $from) {
            return $this->near;
        }
        $text = $this->text;
        while (($dash = strpos($text, ' - ', $from)) !== false) {
            $quote = DriverText::seek($text, ["\n", "'", '"'], $dash, $this->found);
            if ($quote === strlen($text)) {
                break;
            }
            $end = $text[$quote - 1] === '\\' ? $quote - 1 : $quote;
            // 250 characters are 1000 bytes at most
            if ($text[$quote] !== "\n" && $end - $dash >= 8 && $end - $dash <= 1006 && substr_compare($text, ' near ', $end - 6, 6) === 0
                && DriverText::atMost(substr($text, $dash, $end - 6 - $dash), 250)) {
                return $this->near = [$dash, substr($text, $quote + 1, min(100, strspn($text, DriverText::LETTERS, $quote + 1)))];
            }
            $from = $dash + 1;
        }

        return $this->near = [strlen($text), ''];
    }

    /** The first place of the word between the two, or `null`. */
    private function wholeWord(int $at, int $end, string $word): ?int
    {
        $piece = substr($this->text, $at, $end - $at);
        for ($i = $word === '' ? false : strpos($piece, $word); $i !== false; $i = strpos($piece, $word, $i + 1)) {
            if ($this->startsWord($at + $i) && !DriverStatement::inWord($piece[$i + strlen($word)] ?? '')) {
                return $at + $i;
            }
        }

        return null;
    }

    /** May a word start there? Not in the middle of another one, but right after a line break written out. */
    private function startsWord(int $at): bool
    {
        return $at === 0 || !DriverStatement::inWord($this->text[$at - 1])
            || ($at > 1 && $this->text[$at - 2] === '\\' && strpbrk($this->text[$at - 1], 'nrt') !== false);
    }
}
