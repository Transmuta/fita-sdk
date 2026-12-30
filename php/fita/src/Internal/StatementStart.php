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
    /** The spaces that aren't the keyboard's: a text gets them from a page, a document or a phone. */
    public const UNUSUAL = '(?:\xC2[\x85\xA0]|\xE1\x9A\x80|\xE2\x80[\x80-\x8A\xA8\xA9\xAF]|\xE2\x81\x9F|\xE3\x80\x80|\xEF\xBB\xBF)';

    public const SPACE = '(?:\s|' . self::UNUSUAL . ')';

    // a space, or one written out, as in a `var_export`
    private const ONE = '(?:' . self::SPACE . '|\\\\[nrt])';
    public const GAP = '(?&gap)';
    public const MAYBE = '(?&maybe)';

    /**
     * The pieces the expressions repeat, by name: written out each time, they would go over PCRE's limit. A character is
     * its first byte and those that continue it. `any` is one that isn't a space; `column`, the column of an `update`;
     * `inside`, one between parentheses; and `table` is `"public"."full name"`, users, `shop`.`users` or [users], whose
     * quotes have `d`, `b` and `s` in them.
     */
    public const PIECES = '(?(DEFINE)(?<one>' . self::ONE . ')(?<gap>(?&one){1,20})(?<maybe>(?&one){0,20})'
        . '(?<any>(?!' . self::SPACE . ')[^\x80-\xBF][\x80-\xBF]*+)(?<letter>(?!=)(?&any))(?<column>(?&letter){1,300})(?<inside>[^()\x80-\xBF][\x80-\xBF]*+)'
        . '(?<d>[^"\n\x80-\xBF][\x80-\xBF]*+)(?<b>[^`\n\x80-\xBF][\x80-\xBF]*+)(?<s>[^\]\n\x80-\xBF][\x80-\xBF]*+)'
        . '(?<piece>"(?&d){1,100}+"|`(?&b){1,100}+`|\[(?&s){1,100}+\]|[^\s"`(\[\x80-\xFF]|(?=[\x80-\xFF])(?&any))(?<table>(?&piece){1,300})'
        . '(?<alias>(?:(?&gap)(?:as(?&gap))?(?:\w{1,60}|"(?&d){1,60}+"|`(?&b){1,60}+`|\[(?&s){1,60}+\]))?))';

    public const TABLE = '(?&table)';
    public const ALIAS = '(?&alias)';

    /** What MySQL, SQLite and Postgres take between the first word and the table: `update or ignore t`, `delete quick from t`. */
    public const UPDATE = 'update' . self::GAP . '(?:(?:or' . self::GAP . '(?:abort|fail|ignore|replace|rollback)|low_priority|ignore|only)' . self::GAP . '){0,2}';
    public const DELETE = 'delete(?:' . self::GAP . '(?:low_priority|quick|ignore)){0,3}' . self::GAP . 'from' . self::GAP . '(?:only' . self::GAP . ')?';
    public const INTO = '(?:insert(?:' . self::GAP . '\w{1,20}){0,3}|replace(?:' . self::GAP . '(?:low_priority|delayed))?)' . self::GAP . 'into' . self::GAP . self::TABLE;

    /** The groups are the statements with something more to look for. */
    private const STATEMENT = '/' . self::PIECES . '\G' . self::MAYBE . '(?:'
        . self::INTO . self::MAYBE . '(?:\(|(?:as|values|select|with|default|set|overriding)\b)'
        . '|merge' . self::GAP . 'into' . self::GAP . self::TABLE . self::ALIAS . self::GAP . 'using\b'
        . '|' . self::DELETE . self::TABLE . self::ALIAS . self::GAP . '(?:where|using|order|limit|returning)\b'
        . '|with' . self::GAP . '(?:recursive' . self::GAP . ')?' . self::TABLE . self::MAYBE . '(?:\((?&inside){1,1000}+\)' . self::MAYBE . ')?as' . self::MAYBE
        . '(?:(?:not' . self::GAP . ')?materialized' . self::MAYBE . ')?\('
        . '|do' . self::GAP . '(?:cast|convert|sleep|get_lock|release_lock|json_\w{1,30})\('
        . '|call' . self::GAP . '[\w.]{1,300}+\('
        . '|(?<set>update)(?=(?&one))'
        . '|(?<word>(?:create|alter)' . self::GAP . '(?:user|role))(?=(?&one))'
        . '|(?<select>select)(?=(?&one))'
        . ')/i';

    /** What comes in an `update` and in a `create user`, after something on the same line. */
    private const LATER = [
        'set' => '/' . self::PIECES . self::GAP . 'set' . self::GAP . '(?&column)' . self::MAYBE . '=/i',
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

    public const FIRST_WORD = '/(?:insert|replace|merge|update|delete|with|do|call|create|alter|select)(?=' . self::ONE . ')/i';

    /** What a driver says after the statement and a colon, `insert …: Error 1062 (23000): Duplicate entry …`. */
    public const SAID = '/: (?=Error \d{4}(?: \(\w{5}\))?: |ERROR: |ERROR \d{4} |pq: |SQLSTATE\[|SQL logic error|near "|no such (?:table|column): |(?:UNIQUE|NOT NULL|CHECK|FOREIGN KEY) constraint failed)/';

    /** What comes before a database's word on a statement it did not understand. */
    private const BEFORE_NEAR = '/ - |: (?=Error \d|ERROR|pq: |near )/';

    /** The first word of a `merge`, and of the statements with more words than the plain ones. A character is 4 bytes at most. */
    private const LONGER = '/' . self::PIECES . '\b(?:merge(?=' . self::GAP . 'into\b)'
        . '|update(?=' . self::GAP . '(?:(?:or|low_priority|ignore|only)\b|[^\n]{1,1200}?\bjoin\b))'
        . '|delete(?=' . self::GAP . '(?:low_priority|quick|ignore|from' . self::GAP . 'only)\b)'
        . '|replace(?=' . self::GAP . '(?:low_priority|delayed)\b)'
        . '|insert(?=' . self::GAP . '(?:\w{1,20}' . self::GAP . '){0,3}into' . self::GAP . '(?&any){1,300}' . self::GAP . 'as\b))/i';

    /** @var array<string, int> where the next of each pattern is, or the end of the text */
    private array $next = [];

    /** @var array{int, string}|null the next database's word that there is a statement before it, and what it repeats */
    private ?array $near = null;

    /** @var array<string, int> */
    private array $found = [];

    public function __construct(private readonly string $text) {}

    /** The text with `x` in the place of the letters of those words, or `null` if PCRE did not finish the search. */
    public static function blankWords(string $text): ?string
    {
        return preg_replace_callback(self::LONGER, static fn (array $m): string => str_repeat('x', strlen($m[0])), $text);
    }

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
        for ($i = 0; $i < 20 && preg_match('/\G' . self::ONE . '/i', $this->text, $m, 0, $from) === 1; $i++) {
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

    /** Where the next of the pattern is, or the end of the text. A search that failed is one that found. */
    public function next(string $pattern, int $from): int
    {
        if (($this->next[$pattern] ?? -1) < $from) {
            $found = preg_match($pattern, $this->text, $m, PREG_OFFSET_CAPTURE, min($from, strlen($this->text)));
            $this->next[$pattern] = $found === 1 ? $m[0][1] : ($found === 0 ? strlen($this->text) : $from);
        }

        return $this->next[$pattern];
    }

    /** Where the statement between `$at` and what a driver said, at `$last`, starts, or `$last`. */
    public function before(int $at, int $last): int
    {
        $near = $this->near($at);
        // with the database's word that it is a statement, its first word is enough, or the wrong one
        $start = $near[0] <= $last ? $this->wholeWord($at, $near[0], $near[1]) ?? $last : $last;
        $isSure = $near[0] <= $last && $this->text[$near[0]] === ' ';
        for ($first = $this->next(self::FIRST_WORD, $at); $first < $start; $first = $this->next(self::FIRST_WORD, $first + 1)) {
            if ($this->startsWord($first) && ($isSure || $this->isAt($first, $last))) {
                $start = $first;
            }
        }

        return $start;
    }

    /**
     * The next dash, or colon, followed by what a database says of a statement it did not understand, which it repeats
     * from the word that is wrong: `near "selec": syntax error`.
     *
     * @return array{int, string}
     */
    private function near(int $from): array
    {
        if ($this->near !== null && $this->near[0] >= $from) {
            return $this->near;
        }
        $text = $this->text;
        $size = strlen($text);
        for ($mark = $this->next(self::BEFORE_NEAR, $from); $mark < $size; $mark = $this->next(self::BEFORE_NEAR, $mark + 1)) {
            $quote = DriverText::seek($text, ["\n", "'", '"'], $mark, $this->found);
            if ($quote === $size) {
                break;
            }
            $end = $text[$quote - 1] === '\\' ? $quote - 1 : $quote;
            // 250 characters are 1000 bytes at most
            if ($text[$quote] !== "\n" && $end - $mark >= 7 && $end - $mark <= 1006 && substr_compare($text, ' near ', $end - 6, 6) === 0
                && DriverText::atMost(substr($text, $mark, $end - 6 - $mark), 250)) {
                return $this->near = [$mark, substr($text, $quote + 1, min(100, strspn($text, DriverText::LETTERS, $quote + 1)))];
            }
        }

        return $this->near = [$size, ''];
    }

    private const WORD_GOES_ON = '/\G(?!' . self::UNUSUAL . ')[\w\x80-\xFF]/';

    /** The first place of the word between the two, or `null`. */
    private function wholeWord(int $at, int $end, string $word): ?int
    {
        $piece = substr($this->text, $at, $end - $at);
        for ($i = $word === '' ? false : strpos($piece, $word); $i !== false; $i = strpos($piece, $word, $i + 1)) {
            if ($this->startsWord($at + $i) && preg_match(self::WORD_GOES_ON, $piece, $m, 0, $i + strlen($word)) !== 1) {
                return $at + $i;
            }
        }

        return null;
    }

    /** Is there a space, of any kind, right before `$at`? */
    public static function isAfterSpace(string $text, int $at): bool
    {
        return $at > 0 && preg_match('/' . self::SPACE . '\z/', substr($text, max(0, $at - 3), min($at, 3))) === 1;
    }

    /** May a word start there? Not in the middle of another one, but right after a line break written out. */
    private function startsWord(int $at): bool
    {
        return $at === 0 || !DriverStatement::inWord($this->text[$at - 1]) || self::isAfterSpace($this->text, $at)
            || ($at > 1 && $this->text[$at - 2] === '\\' && strpbrk($this->text[$at - 1], 'nrt') !== false);
    }
}
