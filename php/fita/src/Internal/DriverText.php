<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * What a driver writes in a text and never leaves the app (`contract/driver_text.json`): the password in a connection
 * address (`postgres://shop:password@db/shop`), the values of the row that a database quotes in the message of its error
 * (`Key (email)=(…) already exists.`), and those of the statement a library repeats beside it (`DriverStatement`) or an
 * ORM logs (`QueryLog`). The app repeats that text in its own errors and logs, so `Redact` looks for it in every text, and no option lets it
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

    /** The same for Prisma, which writes lines of the app's code there, and for MongoDB's query. */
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
        ['[', '[parameters: ', '', '', 'lastWritten', [']']],
        // pgx, which writes any value of Go there
        ['(', 'unable to encode ', '', '', 'format', []],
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
        ['(', ' (Connection: ', ', SQL: ', '', 'lastOfText', [')']],
        ['(', ' (SQL: ', '', '', 'lastOfText', [')']],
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
        // a number that does not fit, with the expression around it, in MySQL
        ["'", ' value is out of range in ', '', "'", 'last', ["'"]],
        // what Postgres says of a JSON, without the label of its line
        ['"', 'Token ', '', '"', 'upTo', ['" is invalid', '\" is invalid']],
        ['"', 'Expected end of input, but found ', '', '"', 'last', ['"']],
        ['"', 'Expected array element or "]", but found ', '', '"', 'last', ['"']],
        ['"', 'Expected "," or "]", but found ', '', '"', 'last', ['"']],
        ['"', 'Expected ":", but found ', '', '"', 'last', ['"']],
        ['"', 'Expected JSON value, but found ', '', '"', 'last', ['"']],
        ['"', 'Expected string, but found ', '', '"', 'last', ['"']],
        ['"', 'Expected string or "}", but found ', '', '"', 'last', ['"']],
        ['"', 'Expected "," or "}", but found ', '', '"', 'last', ['"']],
        [':', 'JSON data, line ', ': ', '', 'orRest', ["\n", '\n']],
        // asyncpg, which cuts the value: `$1: 'ana' ('str' object cannot be interpreted as an integer)`
        ['(', 'invalid input for query argument $', ': ', '', 'reason', [' (']],
        ["'", 'invalid UUID ', '', "'", 'last', ["'"]],
        ['"', 'invalid UUID ', '', '"', 'last', ['"']],
        // a piece of the statement, in a database that says nothing after it
        ['"', 'near ', '', '"', 'piece', []],
        // MongoDB, the query it could not run
        [':', 'error processing query: ', 'Tree: ', '', 'orRest', ["\nSort: ", '\nSort: ', ' planner returned error']],
        // Hibernate's parameters, and what it read
        ['[', 'binding parameter ', '- [', '', 'lastOfText', [']']],
        ['[', 'extracted value ', '-> [', '', 'lastOfText', [']']],
        ['[', 'extracted value ', '- [', '', 'lastOfText', [']']],
        // EF Core's
        ['[', '[Parameters=[', '', '', 'command', ["], CommandType='"]],
        // TypeORM's and Drizzle's, when the query is in a text of its own
        ['[', '-- PARAMETERS: [', '', '', 'last', [']']],
        ['[', '-- params: [', '', '', 'last', [']']],
        // knex's
        ['[', 'bindings: [', '', '', 'knex', []],
        ['[', 'bindings":[', '', '', 'knex', []],
        ['[', 'bindings\":[', '', '', 'knex', []],
        // Prisma: the object of the call, with the values in it, up to the blank line
        ['{', '` invocation', "{\n", '', 'orRest', ["\n\n"]],
        ['{', '` invocation', '{\n', '', 'orRest', ['\n\n']],
    ];

    /** Postgres's lines, with the two spaces only it writes, in the languages of the server Fita's customers use. */
    private const LINE = '/(?:\n|\\\\n)(?:(?:DETAIL|DETALHE|DETALLE|CONTEXT|CONTEXTO|QUERY|CONSULTA|STATEMENT|COMANDO|SENTENCIA): {2}|(?:LINE|LINHA|L(?:I|Í)NEA) (?:\d{1,9}|\[redacted\]): )/';

    /** What may come after one: another of its lines, a library's, or the stack. */
    private const AFTER_LINE = '/(?:\n|\\\\n)(?:(?:[A-Z]|Ç|Ã|É|Í){4,12}(?: \d{1,9})?: |\[|\(|[ \t]++(?:at |\.\.\. )|Caused by: )/';

    /** What a quote that ends a piece of the statement has after it: the value can have quotes of its own. */
    private const NEAR_END = '/"(?=\z|[\\\\),.:;\'\]}]|' . StatementStart::SPACE . ')/';

    private const HIDDEN_BY_EF = '/\G(?:@?\w{1,100}+=\'\?\'(?: \([^()]{0,400}+\))*+(?:, )?+){1,300}+\]/';

    /** What asyncpg writes after a value that is no address, which may repeat it. */
    private const NOT_ADDRESS = ' does not appear to be an IPv4 or IPv6 ';

    /** What MongoDB puts in `errInfo` when a document does not pass the collection's validation. */
    private const CONSIDERED = '/(?:failingDocumentId|consideredValues?)(?:\\\\*+["\'])?' . StatementStart::SPACE . '{0,20}(?:=>|[:=])' . StatementStart::SPACE . '{0,20}/';

    /** What says that the database is MySQL or MariaDB, where what is between double quotes is a text. */
    private const MYSQL = '/error in your SQL syntax|my_?sql|mariadb|\berror \d{4} \(\w{5}\)|\bSQLSTATE\[\w{5}\]: [^\n:]{1,100}+: [1-9]\d{3} |\bSQLSTATE\[42S\d\d\]|\bER_[A-Z]{2,30}_|\bUnknown column \'|\bDuplicate entry \'/i';

    /** Does the text say that the database is MySQL or MariaDB? */
    public static function isMysql(string $text): bool
    {
        return preg_match(self::MYSQL, $text) !== 0 && preg_match('/\[Microsoft\]|\bORA-\d/', $text) === 0;
    }

    /**
     * The text without the passwords and the values a driver wrote in it. `$mysql` and `$query` are what else is known
     * of it: that the database is MySQL, and that the logger is the one of an ORM's queries. `$gorm` is what GORM logs.
     */
    public static function hide(string $text, bool $mysql = false, bool $query = false, bool $gorm = false): string
    {
        // most texts have none of these characters, and nothing of these to hide
        if (!$query && strpbrk($text, ":'\"({[\n\\`\$") === false && !str_contains($text, ' - ') && !str_contains($text, ' in SQL ') && !str_contains($text, self::NOT_ADDRESS) && !QueryLog::mayBe($text)) {
            return $text;
        }

        return Edits::keepBoth(
            self::passwords($text),
            CommandLog::elixirEdits(...),
            static fn (string $text, bool $isElixir): string => Edits::keepBoth(
                $text,
                CommandLog::edits(...),
                static fn (string $text, bool $isCommand): string => self::statementsAndSentences($text, $mysql, $query, $gorm, $isElixir || $isCommand),
            ),
        );
    }

    private static function statementsAndSentences(string $text, bool $mysql, bool $query, bool $gorm, bool $hasLog): string
    {
        if (!$query) {
            return self::known($text, $mysql, false, $gorm, $hasLog);
        }

        // a text that is only a row goes first: a value in it could be taken for the start of a query
        return QueryLog::hideRow($text) ?? QueryLog::hideOpening(self::known($text, $mysql, true, $gorm, $hasLog));
    }

    /**
     * The text without the values of the queries and of the sentences.
     *
     * What comes first is what the text is, and the rules read it in that order. But where a statement ends is not always
     * certain: a value may have a quote nobody escaped, or a database's error in it, and a text may be many logs, one
     * after the other. So each rule also reads, alone, the text as it came, and what any of the readings hides is hidden.
     */
    private static function known(string $text, bool $mysql, bool $query, bool $gorm, bool $hasLog): string
    {
        $inOrder = self::inOrder($text, $mysql, $query, $gorm);
        // most texts have neither a value nor a statement, and are read once
        if ($inOrder === $text && preg_match(StatementStart::FIRST_WORD, $text) === 0) {
            return $text;
        }
        $hasLog = $hasLog || $inOrder !== $text;

        return Edits::hideAny($text, static function (string $it) use ($text, $inOrder, $mysql, $query, $gorm, $hasLog): array {
            $isMysql = $mysql || self::isMysql($it);
            $told = self::sentences($it, 0);
            $readings = [
                [$it, $it === $text ? $inOrder : self::inOrder($it, $mysql, $query, $gorm)],
                [$it, DriverStatement::hide($it, $isMysql)],
                [$it, DriverStatement::beforeError($it, $isMysql, toLast: true)],
                [$it, $told],
                [$it, QueryLog::hide($it, $query, $isMysql, $gorm, onlyLeads: true)],
                [$it, QueryLog::hideEachStatement($it, $isMysql, $gorm, $hasLog)],
            ];
            $others = [$it];
            // a value in a sentence may have `params: [` in it, which takes what is after it, a query with values too
            $blank = Edits::blankHidden($it, $told);
            if ($blank !== $it) {
                $readings[] = [$blank, self::inOrder($blank, $mysql, $query, $gorm)];
            }
            // in standard SQL a backslash escapes nothing: the quote after it closes the value
            $standard = str_replace("\\'", "x'", $it);
            if ($standard !== $it) {
                $others[] = $standard;
                array_push(
                    $readings,
                    [$standard, self::inOrder($standard, $mysql, $query, $gorm)],
                    [$standard, DriverStatement::hide($standard, $isMysql)],
                    [$standard, DriverStatement::beforeError($standard, $isMysql, toLast: true)],
                    [$standard, QueryLog::hideEachStatement($standard, $isMysql, $gorm, $hasLog)],
                );
            }
            // as though the statements with more words before the table weren't any: what follows them may be read otherwise
            foreach ($others as $other) {
                $plainer = StatementStart::blankWords($other);
                if ($plainer !== $other) {
                    // a search that failed halfway does not let through what it did not look at
                    $readings[] = $plainer === null ? [$other, Redact::REDACTED] : [$plainer, self::inOrder($plainer, $mysql, $query, $gorm)];
                }
            }

            return $readings;
        });
    }

    /**
     * All the rules, one after the other. Knowing the logger never hides less: its rules read what is left of the text
     * after all the others.
     */
    private static function inOrder(string $text, bool $mysql, bool $query, bool $gorm): string
    {
        return self::once($query ? self::once($text, $mysql, false, $gorm) : $text, $mysql, $query, $gorm);
    }

    private static function once(string $text, bool $mysql, bool $query, bool $gorm): string
    {
        $mysql = $mysql || (str_contains($text, '"') && self::isMysql($text));
        // What comes first is what the text is: a query in the value of a sentence isn't one, nor a sentence in the value of
        // a query. So a query after a sentence waits for the sentences before it.
        $order = new Sequence();
        $text = self::queries($text, $mysql, $query, $gorm, $order);
        if ($order->rest > 0) {
            $text = self::queries(self::sentences($text, $order->rest), $mysql, $query, $gorm, null);
        }
        $text = self::sentences($text, 0);

        return str_contains($text, "\n") || str_contains($text, '\n') ? self::lines($text) : $text;
    }

    /** The text without the values of its queries, up to the first one that comes after a sentence. */
    private static function queries(string $text, bool $mysql, bool $query, bool $gorm, ?Sequence $order): string
    {
        // before anything reads the statement in it as one of a sentence
        $text = QueryObjects::hide($text, $mysql, $order);

        return QueryLog::hide(DriverStatement::hide($text, $mysql, $order), $query, $mysql, $gorm, $order);
    }

    /** The text without the values in the sentences that start before the last `$rest` bytes. */
    private static function sentences(string $text, int $rest): string
    {
        if (str_contains($text, 'failingDocumentId') || str_contains($text, 'consideredValue')) {
            $text = self::considered($text, $rest);
        }
        if (str_contains($text, self::NOT_ADDRESS)) {
            $text = self::notAddress($text, $rest);
        }
        // each sentence is only looked for in a text with its sign
        $has = [];
        foreach (['(', '"', "'", '{', '[', ':', 'Q', '`', '$', "\n", '\\'] as $sign) {
            $has[$sign] = str_contains($text, $sign);
        }
        foreach (self::SENTENCES as $sentence) {
            if ($has[$sentence[0]] && str_contains($text, $sentence[1])) {
                $text = self::sentence($text, $sentence, $rest);
            }
        }

        return $text;
    }

    /**
     * How the sentences in the text start, and where the line of Python's does, whose value comes before it.
     *
     * @return array{list<string>, int}
     */
    public static function startsIn(string $text): array
    {
        $starts = ['failingDocumentId', 'consideredValue', ...array_column(self::SENTENCES, 1)];
        $address = strpos($text, self::NOT_ADDRESS);

        return [
            array_values(array_unique(array_filter($starts, static fn (string $start): bool => str_contains($text, $start)))),
            $address === false ? strlen($text) : (int) strrpos("\n" . substr($text, 0, $address), "\n"),
        ];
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
            if (!str_contains(self::SPACE_STARTS, $text[$at] ?? ' ') || preg_match('/\G(?!\xC2\x85)' . StatementStart::SPACE . '/', $text, $m, 0, $at) === 1) {
                return $at;
            }
            $at++;
        }
    }

    /** `scheme://user:password@host`: the password, which may have `/`, `:` and `@` in it when the app didn't encode it. */
    public static function passwords(string $text): string
    {
        if (!str_contains($text, '://')) {
            return $text;
        }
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
    private static function sentence(string $text, array $sentence, int $rest): string
    {
        [, $start, $then, $quote, $how, $marks] = $sentence;
        $found = [];
        $out = '';
        $done = $at = 0;
        $limit = strlen($text) - $rest;
        while (($at = strpos($text, $start, $at)) !== false && $at < $limit) {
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
            if ($from > strlen($text) || !self::atMost(substr($text, $at, $from - $at), str_starts_with($then, '{') || $then === 'Tree: ' ? self::CODE : self::SHORT)) {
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
            'near' => self::nearEnd($text, $from + 1),
            'piece' => self::pieceEnd($text, $from, $found),
            'lastOfText' => ($last = strrpos($text, $marks[0], $from)) === false ? strlen($text) : $last,
            'lastWritten' => self::lastWritten($text, $marks[0], $from, $found) ?? strlen($text),
            'reason' => self::lastWritten($text, self::NOT_ADDRESS, $from, $found) ?? self::lastWritten($text, $marks[0], $from, $found) ?? strlen($text),
            'format' => self::formatEnd($text, $from, $found),
            'command' => self::commandEnd($text, $marks[0], $from, $found),
            'knex' => self::knexEnd($text, $from, $found),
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

    /** The quote that ends the piece of a statement. */
    private static function nearEnd(string $text, int $from): int
    {
        return preg_match(self::NEAR_END, $text, $m, PREG_OFFSET_CAPTURE, min($from, strlen($text))) === 1 ? $m[0][1] : strlen($text);
    }

    /**
     * The same for a piece that has a text of the statement in it, or `null`.
     *
     * @param array<string, int> $found
     */
    private static function pieceEnd(string $text, int $from, array &$found): ?int
    {
        if (($found['piece'] ?? -1) < $from) {
            $found['piece'] = self::nearEnd($text, $from);
        }

        return self::seek($text, ["'"], $from, $found) < $found['piece'] ? $found['piece'] : null;
    }

    /**
     * The last mark of the line, in a value written with its line breaks as `\n`: only a real one ends it.
     *
     * @param array<string, int> $found
     */
    private static function lastWritten(string $text, string $mark, int $from, array &$found): ?int
    {
        $at = strrpos(substr($text, $from, self::seek($text, ["\n"], $from, $found) - $from), $mark);

        return $at === false ? null : $from + $at;
    }

    /**
     * The last end mark of the line, because a value may have one, or the first one further on. With none the text was
     * cut, and it goes to the end, unless EF Core hid the values itself: `@p='?'`.
     *
     * @param array<string, int> $found
     */
    private static function commandEnd(string $text, string $mark, int $from, array &$found): ?int
    {
        $next = self::seek($text, [$mark], $from, $found);
        if ($next < strlen($text)) {
            return self::lastWritten($text, $mark, $from, $found) ?? $next;
        }

        return preg_match(self::HIDDEN_BY_EF, $text, $m, 0, $from) === 1 ? null : $next;
    }

    /**
     * The bracket right before what only knex writes next.
     *
     * @param array<string, int> $found
     */
    private static function knexEnd(string $text, int $from, array &$found): ?int
    {
        $uid = self::seek($text, ['__knexQueryUid'], $from, $found);
        if ($uid === strlen($text)) {
            return null;
        }
        // one for all the lists before it
        if (($found['knex'] ?? -1) < $uid) {
            $found['knex'] = $uid;
            $found['closes'] = (int) strrpos(substr($text, 0, $uid), ']');
        }

        return $found['closes'];
    }

    /**
     * Where the value of pgx ends: at the last ` into text format for ` of the line.
     *
     * @param array<string, int> $found
     */
    private static function formatEnd(string $text, int $from, array &$found): ?int
    {
        $ends = array_filter([self::lastWritten($text, ' into binary format for ', $from, $found), self::lastWritten($text, ' into text format for ', $from, $found)], is_int(...));

        return $ends === [] ? null : max($ends);
    }

    /** Python's `'ana' does not appear to be an IPv4 or IPv6 interface`, where the value comes before the sentence. */
    private static function notAddress(string $text, int $rest): string
    {
        $out = '';
        $done = $at = 0;
        while (($i = strpos($text, self::NOT_ADDRESS, $at)) !== false) {
            $before = substr($text, $at, $i - $at);
            $break = strrpos($before, "\n");
            $line = $break === false ? $at : $at + $break + 1;
            $at = $i + strlen(self::NOT_ADDRESS);
            $said = substr($text, $line, $i - $line);
            // asyncpg's, whose sentence has the value twice
            if (str_contains($said, 'invalid input for query argument $')) {
                continue;
            }
            $number = strlen($said) - strlen(rtrim($said, '0123456789'));
            if ($number > 0) {
                [$start, $end] = [$i - $number, $i];
            } elseif (preg_match('/(?<!\w)b?' . preg_quote(substr($said, -1), '/') . '/', $said, $m, PREG_OFFSET_CAPTURE) === 1 && strpbrk($m[0][0], '"\'') !== false) {
                // the first quote of the line that opens a value: this one may have others inside
                [$start, $end] = [$line + $m[0][1] + strlen($m[0][0]), $i - 1];
            } else {
                continue;
            }
            if ($start < $end && $start <= strlen($text) - $rest) {
                $out .= substr($text, $done, $start - $done) . Redact::REDACTED;
                $done = $end;
            }
        }

        return $out . substr($text, $done);
    }

    /** The text without the values MongoDB says it considered. */
    private static function considered(string $text, int $rest): string
    {
        $out = '';
        $done = $at = 0;
        while (($found = preg_match(self::CONSIDERED, $text, $m, PREG_OFFSET_CAPTURE, $at)) === 1) {
            $start = $m[0][1] + strlen($m[0][0]);
            if ($start > strlen($text) - $rest) {
                break;
            }
            $at = Objects::endOfValue($text, $start);
            if ($at > $start) {
                $out .= substr($text, $done, $start - $done) . Redact::REDACTED;
                $done = $at;
            }
        }

        return $found === false ? $out . Redact::REDACTED : $out . substr($text, $done);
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
