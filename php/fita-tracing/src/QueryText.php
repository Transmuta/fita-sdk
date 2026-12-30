<?php

declare(strict_types=1);

namespace FitaSh\Tracing;

use FitaSh\Internal\DriverStatement;
use FitaSh\Internal\MongoCommands;
use FitaSh\Internal\QueryDocument;
use FitaSh\Internal\Redact;
use FitaSh\Internal\Secrets;
use FitaSh\Internal\StatementStart;
use FitaSh\Internal\StatementValues;

/**
 * The query of a database span (`db.query.text`, `db.statement`) without the values written in it (`queries`, in
 * `contract/driver_text.json`): the app writes some by hand, and some instrumentations put each parameter in the place
 * of its placeholder. What the query does stays: the words, the names and the placeholders.
 *
 * It goes forward over the text, once, and an end that isn't there takes everything up to the end.
 *
 * @internal
 */
final class QueryText
{
    // the systems by how their name starts, as in the contract
    private const LIKE_MYSQL = '/\A(?:mysql|mariadb|bigquery|gcp\.bigquery|neo4j)/';
    private const PLAIN_BACKSLASH = '/\A(?:postgres|sqlite|mssql|microsoft\.sql_server|oracle|cockroachdb|db2|ibm\.db2|h2|hsqldb|derby)/';
    private const DOCUMENT = '/\A(?:mongodb|elasticsearch|opensearch|dynamodb|aws\.dynamodb|couchdb)/';
    private const COMMAND = '/\A(?:redis|valkey|memcached)/';

    // what a backslash is in a text between quotes
    private const ESCAPES = 1;
    private const PLAIN = 2;
    private const UNKNOWN = 3;

    /**
     * What is not a value for sure, and most of a query (words that are not the prefix of a text, spaces and signs),
     * and then the value that is the same in any database: a whole number, or a text with no quote or backslash in it.
     */
    private const STAYS = '/\G(?:' . StatementStart::UNUSUAL . '++|[A-Za-z_@\x80-\xFF]' . QueryDocument::IN_WORD . '*+(?![\'&])|[\s,()=*;<>!+%|~^\]\[]++)*+(\d++(?![\w.])|\'[^\'\\\\]*+\'(?![\'\w\x80-\xFF]))?+/';

    private const SPACE = StatementStart::SPACE;

    private const PAIRS = ['[' => ']', '(' => ')', '<' => '>', '{' => '}'];

    /**
     * The query without the values in it. `$system` is the span's `db.system.name`, or `db.system`, and `$operation` its
     * `db.operation.name`, or `db.operation`, when it has one.
     */
    public static function hide(string $query, string $system, string $operation = ''): string
    {
        return Secrets::around($query, Redact::known(), static fn (string $text): string => self::withoutValues($text, $system, $operation), mark: '?');
    }

    private static function withoutValues(string $query, string $system, string $operation): string
    {
        $system = strtolower($system);
        if (preg_match(self::COMMAND, $system) === 1) {
            return self::command($query);
        }
        $mongodb = str_starts_with($system, 'mongodb');
        if (preg_match('/\A' . self::SPACE . '*+[{[]/', $query) === 1) {
            return QueryDocument::hide($query, $mongodb, $operation);
        }
        if ($mongodb) {
            return self::mongo($query);
        }
        if (preg_match(self::DOCUMENT, $system) === 1) {
            return QueryDocument::hide($query);
        }
        $mysql = preg_match(self::LIKE_MYSQL, $system) === 1;
        $backslash = match (true) {
            $mysql => self::ESCAPES,
            preg_match(self::PLAIN_BACKSLASH, $system) === 1 => self::PLAIN,
            default => self::UNKNOWN,
        };

        // SQLite takes a text between double quotes, and GORM writes its values so
        $areTexts = $mysql || StatementValues::hasTableIn($query, '`');

        return QueryDocument::rewrite($query, self::STAYS, static fn (string $text, int $at): array => self::sql($text, $at, $mysql, $areTexts, $backslash));
    }

    /**
     * A command of MongoDB written as a text: `find users {…}`, `users.find({…})`. What is not a command becomes `?`.
     */
    private static function mongo(string $query): string
    {
        if (preg_match('/\A' . self::SPACE . '*+((?:(?!' . self::SPACE . ')[^{[])++)/', $query, $m) !== 1) {
            return preg_match('/\A' . self::SPACE . '*+\z/', $query) === 1 ? $query : '?';
        }
        $name = explode('(', $m[1], 2)[0];
        $dot = strrpos($name, '.');

        return MongoCommands::isOne($dot === false ? $name : substr($name, $dot + 1))
            ? QueryDocument::hide($query)
            : '?' . QueryDocument::hide(substr($query, strlen($m[0])));
    }

    /**
     * The name and the attributes of a span, without the values of its query, and without a command nobody knows: it is
     * what somebody sent, and goes to the operation and to the name.
     *
     * @param array<string, mixed> $attributes
     * @return array{string, array<string, mixed>}
     */
    public static function hideSpan(string $name, array $attributes): array
    {
        $system = $attributes['db.system.name'] ?? $attributes['db.system'] ?? '';
        $system = is_string($system) ? strtolower($system) : '';
        $texts = static fn (array $keys): array => array_filter($keys, static fn (string $key): bool => is_string($attributes[$key] ?? null));
        $queries = $texts(['db.query.text', 'db.statement']);
        $isRedis = preg_match(self::COMMAND, $system) === 1;
        $isKnown = $isRedis ? Commands::isRedis(...) : (str_starts_with($system, 'mongodb') ? MongoCommands::isOne(...) : null);
        $operations = $isKnown !== null ? $texts(['db.operation.name', 'db.operation']) : [];
        if ($queries === [] && $operations === []) {
            return [$name, $attributes];
        }
        $operation = $operations === [] ? '' : $attributes[reset($operations)];
        $words = [];
        foreach ($operations as $key) {
            array_push($words, ...(preg_split('/' . self::SPACE . '++/', $attributes[$key]) ?: []));
        }
        // some instrumentations name the span after the beginning of the query
        $written = strpbrk($name, '\'"') !== false;
        foreach ($queries as $key) {
            $query = $attributes[$key];
            $written = $written || str_starts_with($query, $name);
            if ($isRedis && preg_match('/\A' . self::SPACE . '*+((?:(?!' . self::SPACE . ').)++)/s', substr($query, 0, QueryDocument::MAX_OUT), $m) === 1) {
                $words[] = $m[1];
            }
            $attributes[$key] = self::hide($query, $system, $operation);
        }
        $name = $written ? self::hide($name, $system, $operation) : $name;
        foreach (array_unique($words) as $word) {
            if ($isKnown === null || $word === '' || $word === '?' || $isKnown($word)) {
                continue;
            }
            foreach ([$word, mb_strtoupper($word), mb_strtolower($word)] as $form) {
                $name = self::hideWord($name, $form);
                foreach ($operations as $key) {
                    $attributes[$key] = self::hideWord($attributes[$key], $form);
                }
            }
        }

        return [$name, $attributes];
    }

    /** The text with the word as `?`, where it is a whole one. */
    private static function hideWord(string $text, string $word): string
    {
        $out = '';
        $done = 0;
        for ($at = strpos($text, $word); $at !== false; $at = strpos($text, $word, $end)) {
            $end = $at + strlen($word);
            if (!DriverStatement::inWord($at > 0 ? $text[$at - 1] : '') && !DriverStatement::inWord($text[$end] ?? '')) {
                $out .= substr($text, $done, $at - $done) . '?';
                $done = $end;
            }
        }

        return $out . substr($text, $done);
    }

    /** @return array{int, ?string} */
    private static function sql(string $text, int $at, bool $mysql, bool $areTexts, int $backslash): array
    {
        $c = $text[$at];
        if (ctype_digit($c)) {
            return [StatementValues::numberEnd($text, $at), '?'];
        }
        $size = strlen($text);
        $next = $text[$at + 1] ?? '';
        $before = $at > 0 ? $text[$at - 1] : '';
        if ($c === "'" || ($c === '"' && $areTexts)) {
            return [self::textEnd($text, $at + 1, $c, $backslash), '?'];
        }
        if ($c === '"' || $c === '`') {
            $end = strpos($text, $c, $at + 1);
            if ($end === false) {
                return [$size, '?'];
            }

            return [$end + 1, $end === $at + 1 || DriverStatement::isName(substr($text, $at + 1, $end - $at - 1)) ? null : '?'];
        }
        if ($c === '-' && $next === '-' && (!$mysql || preg_match('/\G(?:\z|' . self::SPACE . ')/', $text, $m, 0, $at + 2) === 1)) {
            return [$at + strcspn($text, "\n", $at), $mysql ? '-- ?' : '--?'];
        }
        if ($c === '#' && $mysql) {
            return [$at + strcspn($text, "\n", $at), '#?'];
        }
        if ($c === '#' && ctype_digit($next)) {
            return [StatementValues::numberEnd($text, $at + 1), '#?']; // `#tmp1` is a name in SQL Server, and `#7` isn't in any
        }
        if ($c === '/' && $next === '*') {
            $end = self::commentEnd($text, $at + 2);

            return [$end, $end >= $at + 4 && substr_compare($text, '*/', $end - 2, 2) === 0 ? '/*?*/' : '/*?'];
        }
        if (ctype_digit($next) && ($c === '$' || $c === '?' || ($c === ':' && !DriverStatement::inWord($before)))) {
            return [$at + 1 + strspn($text, '0123456789', $at + 1), null]; // a placeholder
        }
        if ($c === '$' && preg_match('/\G\$(?:[A-Za-z_\x80-\xFF][\w\x80-\xFF]*+)?\$/', $text, $m, 0, $at) === 1) {
            return [self::past($text, $m[0], $at + strlen($m[0])), '?'];
        }
        if ($c === '.' && ctype_digit($next)) {
            // `users.2fa`: the name goes on
            return (DriverStatement::inWord($before) && !StatementStart::isAfterSpace($text, $at)) || $before === '"' || $before === '`' || $before === ']'
                ? [QueryDocument::wordEnd($text, $at + 1), null]
                : [StatementValues::numberEnd($text, $at), '?'];
        }

        return self::word($text, $at, $backslash);
    }

    /**
     * A word, or the text that the word is the prefix of: `E'…'`, `N'…'`, `X'…'`, `B'…'`, `U&'…'` and Oracle's
     * `q'[…]'`.
     *
     * @return array{int, ?string}
     */
    private static function word(string $text, int $at, int $backslash): array
    {
        $end = QueryDocument::wordEnd($text, $at);
        if ($end === $at) {
            return [$at + 1, null];
        }
        $word = strtolower(substr($text, $at, min(3, $end - $at)));
        if ($word === 'u' && substr($text, $end, 2) === "&'") {
            return [self::textEnd($text, $end + 2, "'", $backslash), '?'];
        }
        if (($text[$end] ?? '') !== "'" || !in_array($word, ['e', 'n', 'x', 'b', 'q', 'nq'], true)) {
            return [$end, null];
        }
        if ($word === 'q' || $word === 'nq') {
            $open = preg_match('/\G[^\x80-\xBF][\x80-\xBF]*+/', $text, $m, 0, $end + 1) === 1 ? $m[0] : '';

            return [self::past($text, (self::PAIRS[$open] ?? $open) . "'", $end + 1 + strlen($open)), '?'];
        }

        return [self::textEnd($text, $end + 1, "'", $word === 'e' ? self::ESCAPES : $backslash), '?'];
    }

    /** The command stays, when it is one, and the start of its first argument: `GET session:?`. */
    private static function command(string $text): string
    {
        $name = '[A-Za-z][\w.-]{0,29}+';
        if (strlen($text) <= QueryDocument::MAX_OUT && preg_match('/\A' . $name . '(?: \?)*+(?:\n' . $name . '(?: \?)*+)*+\z/', $text) === 1
            && array_filter(explode("\n", $text), static fn (string $line): bool => !Commands::isRedis(explode(' ', $line, 2)[0])) === []) {
            return $text; // already with no values
        }
        if (preg_match('/\A' . self::SPACE . '*+(' . $name . ')(?=\z|' . self::SPACE . ')(?:' . self::SPACE . '++([A-Za-z][A-Za-z_-]{0,39}+:)?)?/', $text, $m) !== 1 || !Commands::isRedis($m[1])) {
            return '?';
        }
        $prefix = $m[2] ?? '';
        if ($prefix === '' && strlen($m[0]) === strlen($text)) {
            return $m[1];
        }

        return $m[1] . ' ' . (strtolower($m[1]) === 'auth' ? '' : $prefix) . '?';
    }

    /** After the quote that closes the text that starts at `$at`. */
    private static function textEnd(string $text, int $at, string $quote, int $backslash): int
    {
        if (StatementValues::isEscapeMark($text, $at, $quote)) {
            return $at + 2;
        }
        $size = strlen($text);
        $stop = $backslash === self::PLAIN ? $quote : $quote . '\\';
        while ($at < $size && ($at += strcspn($text, $stop, $at)) < $size) {
            $next = $text[$at + 1] ?? '';
            if ($text[$at] === '\\') {
                // where this text ends depends on the database, and nobody said which one it is
                if ($backslash === self::UNKNOWN && $next === $quote) {
                    return $size;
                }
                $at += $backslash === self::ESCAPES || $next === '\\' ? 2 : 1;
            } elseif ($next === $quote) {
                $at += 2;
            } elseif (DriverStatement::closes($text, $at)) {
                return $at + 1;
            } else {
                $at++;
            }
        }

        return $size;
    }

    /** The end of a comment, which may have others inside it, or of the text when it does not close. */
    private static function commentEnd(string $text, int $at): int
    {
        for ($depth = 1; $depth > 0; $at += 2) {
            // `/*/` is only an opening
            if (preg_match('~/\*|\*/~', $text, $m, PREG_OFFSET_CAPTURE, $at) !== 1) {
                return strlen($text);
            }
            $at = $m[0][1];
            $depth += $m[0][0] === '/*' ? 1 : -1;
        }

        return $at;
    }

    /** After the first `$mark` from `$at` on, or the end of the text. */
    private static function past(string $text, string $mark, int $at): int
    {
        $found = $at < strlen($text) ? strpos($text, $mark, $at) : false;

        return $found === false ? strlen($text) : $found + strlen($mark);
    }
}
