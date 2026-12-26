<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * What an error says besides its type, message and stack (`contract/error_details.json`): the code and the names that
 * PHP's database drivers put on it (`23505` and the constraint that was broken), and the ones an error class of the
 * app has as public properties.
 *
 * A closed list, and never everything on the error: a driver also writes the row's values (Postgres's `DETAIL`), and
 * an HTTP client keeps the whole request with its headers.
 *
 * @internal
 */
final class ErrorDetails
{
    private const NAMES = [
        'code', 'errno', 'syscall', 'hostname', 'address', 'port', 'status', 'statusCode', 'severity', 'sqlState',
        'schema', 'table', 'column', 'constraint',
    ];
    private const MAX_TEXT = 200;
    private const MAX_ERRORS = 10;

    /**
     * Where each driver writes the names, in the first line of its message (PDO and mysqli give no other place). Only
     * for a broken constraint and a missing table or column, whose messages quote identifiers and never a value.
     */
    private const IN_MESSAGE = [
        // Postgres
        '/ constraint "(?<constraint>[^"]+)"/',
        '/ (?:relation|table) "(?<table>[^"]+)"/',
        '/ column "(?<column>[^"]+)"/',
        // MySQL and MariaDB
        '/ for key \'(?:[^\'.]+\.)?(?<constraint>[^\']+)\'\z/',
        '/\(`(?<schema>[^`]+)`\.`(?<table>[^`]+)`, CONSTRAINT `(?<constraint>[^`]+)`/',
        '/ Column \'(?<column>[^\']+)\' cannot be null\z/',
        // SQLite
        '/ (?:UNIQUE|NOT NULL) constraint failed: (?<table>[^\s.,]+)\.(?<column>[^\s.,]+)\z/',
    ];

    /**
     * The details of the error and of what caused it, by name: the closest to the error the app saw wins.
     *
     * @return array<string, string|int|float>
     */
    public static function of(mixed $error): array
    {
        $out = [];
        $seen = [];
        $waiting = [$error];
        while ($waiting !== [] && count($seen) < self::MAX_ERRORS) {
            $current = array_shift($waiting);
            if (!$current instanceof \Throwable || isset($seen[spl_object_id($current)])) {
                continue;
            }
            $seen[spl_object_id($current)] = true;
            $out += self::own($current);
            array_push($waiting, ...self::inside($current));
            $waiting[] = $current->getPrevious();
        }

        return $out;
    }

    /**
     * The details on this error alone.
     *
     * @return array<string, string|int|float>
     */
    public static function own(\Throwable $error): array
    {
        try {
            // the public properties, and what PHP keeps behind a method
            $raw = ['code' => $error->getCode() ?: null] + get_object_vars($error);
            if ($error instanceof \PDOException && is_array($error->errorInfo)) {
                [$raw['sqlState'], $raw['errno'], $said] = $error->errorInfo + [null, null, null];
                $raw += self::inMessage(self::text($raw['sqlState']), self::text($said));
            } elseif ($error instanceof \mysqli_sql_exception) {
                $raw['sqlState'] = $error->getSqlState();
                $raw += self::inMessage($raw['sqlState'], $error->getMessage());
            } elseif (method_exists($error, 'getSQLState')) {
                // Doctrine's drivers
                $raw['sqlState'] = $error->getSQLState();
                $raw += self::inMessage(self::text($raw['sqlState']), self::text(explode("\n", $error->getMessage(), 2)[0]));
            }
        } catch (\Throwable) {
            return [];
        }
        $out = [];
        foreach (self::NAMES as $name) {
            $value = $raw[$name] ?? null;
            if (is_string($value) && $value !== '') {
                $out[$name] = Text::cut($value, self::MAX_TEXT);
            } elseif (is_int($value) || (is_float($value) && is_finite($value))) {
                $out[$name] = $value;
            }
        }

        return $out;
    }

    /**
     * The errors inside one that gathers several (Symfony Messenger's `HandlerFailedException`).
     *
     * @return list<\Throwable>
     */
    public static function inside(\Throwable $error): array
    {
        if (!method_exists($error, 'getWrappedExceptions')) {
            return [];
        }
        try {
            $all = $error->getWrappedExceptions();
        } catch (\Throwable) {
            return [];
        }

        return array_slice(array_values(array_filter(is_array($all) ? $all : [], static fn (mixed $e): bool => $e instanceof \Throwable)), 0, self::MAX_ERRORS);
    }

    private static function text(mixed $value): string
    {
        return is_string($value) ? $value : '';
    }

    /**
     * The names in the driver's message, of a class of error that writes no value next to them.
     *
     * @return array<string, string>
     */
    private static function inMessage(string $sqlState, string $message): array
    {
        if (!str_starts_with($sqlState, '23') && !str_starts_with($sqlState, '42')) {
            return [];
        }
        $line = ' ' . trim(explode("\n", $message, 2)[0]);
        $out = [];
        foreach (self::IN_MESSAGE as $pattern) {
            if (preg_match($pattern, $line, $m) === 1) {
                $out += array_filter($m, 'is_string', ARRAY_FILTER_USE_KEY);
            }
        }

        return $out;
    }
}
