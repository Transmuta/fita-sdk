<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The message of an error, without the row's values that PHP's database drivers write in it: Postgres puts the row in
 * `DETAIL`, MySQL the repeated value in `Duplicate entry '…'`, and Laravel writes the whole query with its values. In
 * the other languages the driver keeps those apart from the message; in PHP the message is the only place.
 *
 * What says where it broke stays: the SQLSTATE, the constraint, the table, the column and the query with its `?`.
 *
 * @internal
 */
final class DriverMessage
{
    /** How far down the chain a driver's error is looked for. */
    private const DEPTH = 5;

    /**
     * Where a driver writes a value, and what goes in its place. Here the text is known to be the driver's, from its
     * start to its end, and more goes away than in any text (`DriverText`, which looks at what is left): the whole
     * lines, and a value with the sentence's own marks in it.
     */
    private const VALUES = [
        // Postgres: the row, the parameters and the piece of the query, each on lines of its own
        '/\n(?:DETAIL|CONTEXT|LINE \d+|QUERY|WHERE):.*\z/s' => '',
        // `invalid input syntax for type integer: "abc"`, `malformed array literal: "{abc"`
        '/: ".*"\s*\z/s' => ': "' . Redact::REDACTED . '"',
        // `syntax error at or near "'ana@example.com'"`; a word (a name, a keyword) stays
        '/ at or near "(?![A-Za-z_]+"\s*\z).*"\s*\z/s' => ' at or near "' . Redact::REDACTED . '"',
        // MySQL: `Duplicate entry 'ana@example.com' for key 'users.email'`, `Incorrect integer value: 'abc' for column 'age'`
        '/\bDuplicate entry \'.*\'(?= for key )/s' => 'Duplicate entry \'' . Redact::REDACTED . '\'',
        '/ value: \'.*\'(?= for (?:function|column) |\s*\z)/s' => ' value: \'' . Redact::REDACTED . '\'',
        // the piece of the query around a syntax error
        '/ near \'.*\'(?= at line \d+)/s' => ' near \'' . Redact::REDACTED . '\'',
    ];

    /** What says that a text carries a driver's message: PDO's prefix, and the warning of the `pg_*` functions. */
    private const MARKS = ['SQLSTATE[', 'Query failed: ERROR:'];

    /** The error's message as it goes to Fita. Without a policy, the secrets are those of the names the SDK knows. */
    public static function of(\Throwable $error, ?Redact $policy = null): string
    {
        return self::scrub($error->getMessage(), $error, $policy);
    }

    /** Is there a value to take out of `$text`, the message of `$error` or a text that carries it? */
    public static function scrub(string $text, \Throwable $error, ?Redact $policy = null): string
    {
        $policy ??= Redact::known();
        $found = false;
        for ($current = $error, $i = 0; $current !== null && $i < self::DEPTH; $current = $current->getPrevious(), $i++) {
            if ($current instanceof \PDOException || $current instanceof \mysqli_sql_exception || method_exists($current, 'getSQLState')) {
                $raw = $current->getMessage();
                if ($raw !== '' && str_contains($text, $raw)) {
                    $text = str_replace($raw, self::clean($raw, $current, $policy), $text);
                    $found = true;
                }
            }
        }

        // the app wrote the driver's message in an error of its own, without the driver's as the cause
        return $found ? $text : self::text($text, $policy);
    }

    /**
     * A text of the app that carries a driver's message (`$logger->error($e->getMessage())`), without the values. Here
     * there is no error to give the query with its `?`, and the one Laravel wrote is left out whole.
     */
    public static function text(string $text, ?Redact $policy = null): string
    {
        foreach (self::MARKS as $mark) {
            $at = strpos($text, $mark);
            if ($at === false) {
                continue;
            }
            $said = substr($text, $at);
            $sql = strpos($said, ', SQL: ');
            $where = '';
            if ($sql !== false) {
                $said = substr($said, 0, $sql);
                $connection = strpos($said, ' (Connection: ');
                $where = ($connection !== false ? substr($said, $connection) : '') . ', SQL: ' . Redact::REDACTED . ')';
                $said = $connection !== false ? substr($said, 0, $connection) : $said;
            }

            return substr($text, 0, $at) . self::values($said, $policy ?? Redact::known()) . (str_contains($where, "\n") ? '' : $where);
        }

        return $text;
    }

    /**
     * The same in each text of the fields.
     *
     * @param array<array-key, mixed> $fields
     * @return array<array-key, mixed>
     */
    public static function fields(array $fields, Redact $policy, int $depth = 0): array
    {
        foreach ($fields as $k => $v) {
            if (is_string($v)) {
                $clean = self::text($v, $policy);
                if ($clean !== $v) {
                    $fields[$k] = $clean;
                }
            } elseif (is_array($v) && $depth < self::DEPTH) {
                $fields[$k] = self::fields($v, $policy, $depth + 1);
            }
        }

        return $fields;
    }

    private static function clean(string $message, \Throwable $error, Redact $policy): string
    {
        // Laravel's QueryException: after the driver's text comes the query with the values in place of each `?`
        $said = $error->getPrevious()?->getMessage() ?? '';
        $at = method_exists($error, 'getSql') && str_starts_with($message, $said) ? strpos($message, ', SQL: ', strlen($said)) : false;
        if ($at === false) {
            return self::values($message, $policy);
        }
        // `Query`, and not Laravel's `SQL`: after that one `DriverText` hides the whole statement, because there the values
        // have no quotes around them
        $where = substr($message, strlen($said), $at - strlen($said));
        $sql = $error->getSql();

        $mysql = DriverText::isMysql($said);
        $query = is_string($sql) ? $policy->around($sql, static fn (string $text): string => DriverStatement::query($text, $mysql)) : '';

        return self::values($said, $policy) . $where . ', Query: ' . $query . ')';
    }

    /** What the driver itself wrote, without the values. */
    private static function values(string $message, Redact $policy): string
    {
        return $policy->around($message, static function (string $text): string {
            foreach (self::VALUES as $pattern => $clean) {
                $text = preg_replace($pattern, $clean, $text) ?? Redact::REDACTED;
            }

            return DriverText::hide($text);
        });
    }
}
