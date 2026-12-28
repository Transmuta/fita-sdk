<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * What a driver writes in a text and never leaves the app (`contract/driver_text.json`): the password in a connection
 * address (`postgres://shop:password@db/shop`), the values of the row that a database quotes in the message of its error
 * (`Key (email)=(…) already exists.`), and those of the statement a library repeats beside it (`DriverStatement`). The
 * app repeats that text in its own errors and logs, so `Redact` looks for it in every text, and no option lets it
 * through. What is only known of a driver's own error is in `DriverMessage`.
 *
 * What says where it broke stays: the user and the host of the address, the constraint, the table and the columns.
 *
 * Each search goes only forward, and remembers what it found (`$found`): the text comes from outside.
 *
 * @internal
 */
final class DriverText
{
    /** What ends an address in a text. */
    private const OUTSIDE = " \t\n\r\v\f\"'`<>";

    /** The first bytes of Unicode's spaces, which other characters have too. */
    private const SPACE_STARTS = "\xC2\xE1\xE2\xE3\xEF";

    /** How far the columns of a key go, in characters: `Key (email)=(`. */
    private const COLUMNS = 1000;

    /** How long the type a sentence names is, and what may be a word or a name, in characters. */
    private const SHORT = 300;

    /** The same for Prisma, which writes lines of the app's code there. */
    private const CODE = 2000;

    /** How much of a line is read to know that its value is already gone. */
    private const LINE_START = 2000;

    /** A password with a space in it, which only a wrong address has: up to the `@`, near and on the same line. */
    private const WITH_SPACES = '/\G(?:[^\n"\'`<>@\x80-\xBF][\x80-\xBF]*+){1,100}+(?=@)/';

    /** What a word of SQL is made of. */
    public const LETTERS = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_';

    /** And the name of a table or a column. */
    private const NAME = self::LETTERS . '0123456789.$ -';

    /**
     * The sentences of the databases, by a character every one of these texts has: what comes before the value; what
     * comes after the type, in one that names a type; the quote that opens the value, which a `var_export` or a
     * `json_encode` may have escaped; how the value's end is found, and the marks of that end.
     */
    private const SENTENCES = [
        // Postgres, in any language of the server: `Key (email)=(ana@example.com) already exists.`
        ['(', ')=(', '', '', 'key', [') already exists', ') is not present in', ') is still referenced', ') conflicts with']],
        ['(', 'Failing row contains (', '', '', 'row', []],
        ['"', 'invalid input syntax for ', ': ', '"', 'last', ['"']],
        ['"', 'invalid input value for ', ': ', '"', 'last', ['"']],
        ['"', 'malformed array literal: ', '', '"', 'last', ['"']],
        ['"', 'malformed record literal: ', '', '"', 'last', ['"']],
        ['"', 'field value out of range: ', '', '"', 'last', ['"']],
        ['"', 'value ', '', '"', 'upTo', ['" is out of range', '\" is out of range']],
        ['"', ' at or near ', '', '"', 'near', []],
        ['"', 'column ', '', '"', 'column', ['" does not exist', '\" does not exist']],
        // SQLite
        ['"', 'near ', '', '"', 'word', ['": syntax error', '\": syntax error']],
        ['"', 'unrecognized token: ', '', '"', 'last', ['"']],
        // MySQL and MariaDB
        ["'", 'Duplicate entry ', '', "'", 'entry', ["' for key"]],
        ["'", 'Truncated incorrect ', ' value: ', "'", 'last', ["'"]],
        ["'", ' value: ', '', "'", 'upTo', ["' for column", "' for function"]],
        ["'", ' near ', '', "'", 'upTo', ["' at line "]],
        // SQL Server
        ['(', 'The duplicate key value is (', '', '', 'orRest', [').']],
        ["'", 'varchar value ', '', "'", 'upTo', ["' to data type"]],
        ["'", 'Truncated value: ', '', "'", 'last', ["'"]],
        // Oracle
        ['(', 'row with column values (', '', '', 'last', [')']],
        // MongoDB
        ['{', 'dup key: {', '', '', 'last', ['}']],
        // what a library adds: Drizzle's and SQLAlchemy's parameters
        ["\n", "\nparams: ", '', '', 'orRest', []],
        ['\\', '\nparams: ', '', '', 'orRest', []],
        ['[', '[parameters: ', '', '', 'last', [']']],
        // Go, about an address it could not read
        ['"', 'invalid port ', '', '"', 'upTo', ['" after host', '\" after host']],
        ['"', 'invalid URL escape ', '', '"', 'last', ['"']],
        // Postgres, a value that does not fit its format
        ['"', 'invalid value ', '', '"', 'upTo', ['" for "', '\" for \"']],
        // Java's Postgres driver: a value of the wrong type, and the statement with a quote that never closes
        [':', 'Bad value for type ', ' : ', '', 'orRest', ["\n", '\n']],
        [':', 'Bad value for type timestamp/date/time: ', '', '', 'orRest', ["\n", '\n']],
        ['Q', ' started at position ', ' in SQL ', '', 'orRest', ['. Expected ']],
        // Laravel writes the values in the statement with no quotes: the whole of it goes
        ['(', ' (Connection: ', ', SQL: ', '', 'lastOfText', []],
        ['(', ' (SQL: ', '', '', 'lastOfText', []],
        // more of Postgres
        ['"', 'role ', '', '"', 'column', ['" does not exist', '\" does not exist']],
        ['"', 'database ', '', '"', 'column', ['" does not exist', '\" does not exist']],
        ['"', 'relation ', '', '"', 'column', ['" does not exist', '\" does not exist']],
        ['"', 'invalid value for parameter ', ': ', '"', 'last', ['"']],
        ['"', ' in tsquery: ', '', '"', 'last', ['"']],
        ['"', 'time zone ', '', '"', 'upTo', ['" not recognized', '\" not recognized']],
        // more of SQLite
        ['"', 'no such column: ', '', '"', 'column', ['" - should this be', '\" - should this be']],
        [':', 'no such column: ', '', '', 'unlessNamed', []],
        ["'", 'bad JSON path: ', '', "'", 'last', ["'"]],
        // more of MySQL
        ["'", 'XPATH syntax error: ', '', "'", 'last', ["'"]],
        ["'", " can't be set to the value of ", '', "'", 'last', ["'"]],
        ["'", 'Unknown column ', '', "'", 'column', ["' in '"]],
        ["'", 'Unknown database ', '', "'", 'lastName', ["'"]],
        // more of MongoDB
        ["'", 'Failed to parse ', ' ', "'", 'upTo', ["' in \$convert"]],
        ["'", 'Error parsing date string ', '', "'", 'upTo', ["'; "]],
        ['"', 'unrecognized time zone identifier: ', '', '"', 'last', ['"']],
        ['{', ' with non-numeric argument: {', '', '', 'last', ['}']],
        ['{', ' of non-numeric type. {', '', '', 'upTo', ['} has the field ']],
        ['{', 'Cannot create field ', ' in element {', '', 'last', ['}']],
        [':', 'unknown operator: ', '', '', 'unlessNamed', []],
        ['$', 'Unknown expression ', '', '', 'unlessNamed', []],
        ["'", 'no such command: ', '', "'", 'last', ["'"]],
        // Redis, and its client for Python
        ["'", 'unknown command ', '', "'", 'upTo', ["', with args beginning"]],
        ['`', 'unknown command ', '', '`', 'upTo', ['`, with args beginning']],
        ["'", 'with args beginning with: ', '', "'", 'last', ["'"]],
        ['`', 'with args beginning with: ', '', '`', 'last', ['`']],
        ["'", 'unknown subcommand ', '', "'", 'upTo', ["'. Try "]],
        ["'", ' for CONFIG SET - ', '', "'", 'last', ["'"]],
        ["'", 'Error in ACL SETUSER modifier ', '', "'", 'upTo', ["': "]],
        ["'", 'user_script:', ' near ', "'", 'last', ["'"]],
        ['(', 'Command # ', ' (', '', 'upTo', [') of pipeline caused error']],
        // Prisma: the object of the call, with the values in it, up to the blank line
        ['{', '` invocation', "{\n", '', 'orRest', ["\n\n"]],
        ['{', '` invocation', '{\n', '', 'orRest', ['\n\n']],
    ];

    /** Postgres's lines, with the two spaces only it writes, in the languages of the server Fita's customers use. */
    private const LINE = '/(?:\n|\\\\n)(?:(?:DETAIL|DETALHE|DETALLE|CONTEXT|CONTEXTO|QUERY|CONSULTA|STATEMENT|COMANDO|SENTENCIA): {2}|(?:LINE|LINHA|L(?:I|Í)NEA) \d{1,9}: )/';

    /** What may come after one: another of its lines, a library's, or the stack. */
    private const AFTER_LINE = '/(?:\n|\\\\n)(?:(?:[A-Z]|Ç|Ã|É|Í){4,12}(?: \d{1,9})?: |\[|\(|[ \t]++(?:at |\.\.\. )|Caused by: )/';

    /** The text without the passwords and the values a driver wrote in it. */
    public static function hide(string $text): string
    {
        // most texts have none of these characters, and nothing of these to hide
        if (strpbrk($text, ":'\"({[\n\\`\$") === false && !str_contains($text, ' - ') && !str_contains($text, ' in SQL ')) {
            return $text;
        }
        if (str_contains($text, '://')) {
            $text = self::passwords($text);
        }
        $text = DriverStatement::hide($text);
        // each sentence is only looked for in a text with its sign
        $has = [];
        foreach (['(', '"', "'", '{', '[', ':', 'Q', '`', '$', "\n", '\\'] as $sign) {
            $has[$sign] = str_contains($text, $sign);
        }
        foreach (self::SENTENCES as $sentence) {
            if ($has[$sentence[0]] && str_contains($text, $sentence[1])) {
                $text = self::sentence($text, $sentence);
            }
        }

        return $has["\n"] || ($has['\\'] && str_contains($text, '\n')) ? self::lines($text) : $text;
    }

    /**
     * Where the first of the marks is from there on, or the end of the text. A mark already found further on, or that
     * is in no other place, is not looked for again: without this, a text with the same beginning thousands of times
     * would be read to the end each time.
     *
     * @param list<string> $marks
     * @param array<string, int> $found
     */
    public static function seek(string $text, array $marks, int $from, array &$found): int
    {
        $first = strlen($text);
        foreach ($marks as $mark) {
            if (($found[$mark] ?? -1) < $from) {
                $at = strpos($text, $mark, $from);
                $found[$mark] = $at === false ? strlen($text) : $at;
            }
            $first = min($first, $found[$mark]);
        }

        return $first;
    }

    /**
     * The last mark of the line of `$from`, or the end of the text: a value may have a line break in it. In a text
     * that was escaped, the line break is written as `\n`.
     *
     * @param array<string, int> $found
     */
    private static function lastOfLine(string $text, string $mark, int $from, array &$found): int
    {
        // the mark can go over the end of the line: what counts is where it starts
        $end = self::seek($text, ["\n", '\n'], $from, $found) + strlen($mark) - 1;
        $at = strrpos(substr($text, $from, $end - $from), $mark);

        return $at === false ? strlen($text) : $from + $at;
    }

    /** Does the text have at most that many characters? */
    public static function atMost(string $text, int $most): bool
    {
        // the bytes that start a character
        return strlen($text) <= $most || (strlen($text) <= 4 * $most && preg_match_all('/[^\x80-\xBF]/', $text) <= $most);
    }

    /** Where the address stops: at a space, Unicode's too, a quote, `<`, `>` or one of `$also`. */
    private static function outside(string $text, string $also, int $at): int
    {
        while (true) {
            $at += strcspn($text, self::OUTSIDE . $also . self::SPACE_STARTS, $at);
            if (!str_contains(self::SPACE_STARTS, $text[$at] ?? ' ') || preg_match('/\G' . StatementStart::SPACE . '/', $text, $m, 0, $at) === 1) {
                return $at;
            }
            $at++;
        }
    }

    /** `scheme://user:password@host`: the password, which may have `/`, `:` and `@` in it when the app didn't encode it. */
    private static function passwords(string $text): string
    {
        $size = strlen($text);
        $found = [];
        $out = '';
        $done = $at = $end = 0;
        while ($at < $size && ($at = strpos($text, '://', $at)) !== false) {
            $at += 3;
            $colon = self::outside($text, '/?#@:', $at);
            // `[::1]` is a host, and what comes after a host is its port
            if ($colon >= $size || $text[$colon] !== ':' || $text[$at] === '[') {
                continue;
            }
            $start = $colon + 1;
            $port = $start + strspn($text, '0123456789', $start);
            if ($port >= $size || self::outside($text, '/?#,;)]}', $port) === $port) {
                continue;
            }
            if ($end < $start) {
                $end = self::outside($text, '', $start);
            }
            $last = self::seek($text, ['@'], $start, $found);
            if ($last >= $end) {
                // 100 characters are 400 bytes at most: without an `@` that near, there is nothing to match
                if ($last <= $start + 400 && preg_match(self::WITH_SPACES, $text, $m, 0, $start) === 1) {
                    $out .= substr($text, $done, $start - $done) . Redact::REDACTED;
                    $done = $at = $start + strlen($m[0]);
                    continue;
                }
                // no `@` until the end of the address: no other one starts in it with a password
                $at = $end;
                continue;
            }
            while (($text[$more = self::outside($text, '/?#@', $last + 1)] ?? '') === '@') {
                $last = $more;
            }
            $at = $last;
            if ($last > $start) {
                $out .= substr($text, $done, $start - $done) . Redact::REDACTED;
                $done = $last;
            }
        }

        return $out . substr($text, $done);
    }

    /**
     * The text with the values of one of `SENTENCES` hidden.
     *
     * @param array{string, string, string, string, string, list<string>} $sentence
     */
    private static function sentence(string $text, array $sentence): string
    {
        [, $start, $then, $quote, $how, $marks] = $sentence;
        $found = [];
        $out = '';
        $done = $at = 0;
        while (($at = strpos($text, $start, $at)) !== false) {
            $at += strlen($start);
            $from = self::valueStart($text, $at, $then, $quote, $found);
            if ($from === null) {
                continue;
            }
            $to = self::valueEnd($text, $from, $how, $marks, $found);
            if ($to === null || $to <= $from) {
                continue;
            }
            $out .= substr($text, $done, $from - $done) . Redact::REDACTED;
            $done = $at = $to;
        }

        return $out . substr($text, $done);
    }

    /**
     * Where the value starts, after the type and the quote its sentence has.
     *
     * @param array<string, int> $found
     */
    private static function valueStart(string $text, int $at, string $then, string $quote, array &$found): ?int
    {
        $from = $at;
        if ($then !== '') {
            $from = self::seek($text, [$then], $at, $found) + strlen($then);
            if ($from > strlen($text) || !self::atMost(substr($text, $at, $from - $at), str_starts_with($then, '{') ? self::CODE : self::SHORT)) {
                return null;
            }
        }
        if ($quote === '') {
            return $from;
        }
        $from += strspn($text, '\\', $from);

        return ($text[$from] ?? '') === $quote ? $from + 1 : null;
    }

    /**
     * Where the value ends, or `null` when what is there isn't one of these sentences.
     *
     * @param list<string> $marks
     * @param array<string, int> $found
     */
    private static function valueEnd(string $text, int $from, string $how, array $marks, array &$found): ?int
    {
        $to = match ($how) {
            'key' => self::keyEnd($text, $from, $marks, $found),
            'row' => self::rowEnd($text, $from),
            'near' => preg_match('/"(?=\z|[\s\\\\),.:;\'\]}])/', $text, $m, PREG_OFFSET_CAPTURE, min($from + 1, strlen($text))) === 1 ? $m[0][1] : strlen($text),
            'lastOfText' => ($last = strrpos($text, ')', $from)) === false ? strlen($text) : $last,
            'unlessNamed' => self::unlessNamed($text, $from, $found),
            'last', 'lastName', 'entry' => self::lastOfLine($text, $marks[0], $from, $found),
            default => self::seek($text, $marks, $from, $found),
        };
        if ($to === null || $to <= $from) {
            return null;
        }
        if ($how === 'entry' && $to === strlen($text)) {
            return self::seek($text, $marks, $from, $found);
        }
        if (in_array($how, ['upTo', 'word', 'column'], true) && $to === strlen($text)) {
            return null;
        }
        if (in_array($how, ['near', 'word', 'column', 'lastName'], true) && self::isKept(substr($text, $from, $to - $from), $how)) {
            return null;
        }

        return $to;
    }

    /**
     * The rest of the line, unless what is there, with no quotes around it, is a name and nothing else.
     *
     * @param array<string, int> $found
     */
    private static function unlessNamed(string $text, int $from, array &$found): ?int
    {
        if (strpbrk($text[$from] ?? '', "\"'\\") !== false) {
            return null;
        }
        $to = self::seek($text, ["\n", '\n'], $from, $found);
        $end = min($to, $from + strspn($text, self::NAME, $from));
        if ($end === $to) {
            return null;
        }
        $cut = substr_compare($text, '…', $end, strlen('…')) === 0;
        $isAll = ($cut || strpbrk($text[$end], "\"'\\)]},;:") !== false) && DriverStatement::closes($text, $cut ? $end + strlen('…') - 1 : $end);

        return $isAll ? null : $to;
    }

    /** Is it not a value, but the name of a column, or a word of SQL or only signs? */
    private static function isKept(string $piece, string $how): bool
    {
        if (!self::atMost($piece, self::SHORT)) {
            return false;
        }
        if ($how === 'column' || $how === 'lastName') {
            return strspn($piece, self::NAME) === strlen($piece);
        }

        return strspn($piece, self::LETTERS) === strlen($piece) || strcspn($piece, self::LETTERS . '0123456789\'"') === strlen($piece);
    }

    /**
     * Where the value of a key ends, when what comes before it is a list of columns.
     *
     * @param list<string> $marks
     * @param array<string, int> $found
     */
    private static function keyEnd(string $text, int $from, array $marks, array &$found): ?int
    {
        // only what is near: from the start of the text, each one would read it all again
        $start = max(0, $from - 4 * self::COLUMNS);
        $near = substr($text, $start, $from - $start);
        $open = strrpos(substr($near, 0, -3), ' (');
        if ($open === false || !self::atMost(substr($near, $open), self::COLUMNS) || strpos($near, "\n", $open) !== false) {
            return null;
        }
        $end = self::seek($text, $marks, $from, $found);

        return $end < strlen($text) ? $end : self::lastOfLine($text, ')', $from, $found);
    }

    /** The parenthesis that closes a whole row: the one with nothing of the sentence after it. */
    private static function rowEnd(string $text, int $from): int
    {
        while (($at = strpos($text, ')', $from)) !== false) {
            $after = $at + (($text[$at + 1] ?? '') === '.' ? 2 : 1);
            if (!isset($text[$after]) || strpbrk($text[$after], "\n\"'\\]") !== false) {
                return $at;
            }
            $from = $at + 1;
        }

        return strlen($text);
    }

    /** The text without what is in Postgres's lines, each up to the next label. */
    private static function lines(string $text): string
    {
        $found = [];
        $out = '';
        $done = $at = 0;
        while (($line = preg_match(self::LINE, $text, $m, PREG_OFFSET_CAPTURE, $at)) === 1) {
            $at = $m[0][1] + strlen($m[0][0]);
            // the sentence stays when its value is already gone: it says the constraint's columns
            $said = substr($text, $at, min(self::seek($text, ["\n", '\n'], $at, $found) - $at, self::LINE_START));
            if (str_starts_with($said, Redact::REDACTED) || str_contains($said, ')=(' . Redact::REDACTED) || str_contains($said, 'contains (' . Redact::REDACTED)) {
                continue;
            }
            $out .= substr($text, $done, $at - $done) . Redact::REDACTED;
            $after = preg_match(self::AFTER_LINE, $text, $m, PREG_OFFSET_CAPTURE, $at);
            $done = $at = $after === 1 ? $m[0][1] : strlen($text);
        }

        // a search that failed halfway does not let through what it did not look at
        return $line === false ? $out . Redact::REDACTED : $out . substr($text, $done);
    }
}
