<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * Is an item about an error of MySQL or MariaDB (`items`, in `contract/driver_text.json`)? There, what is between
 * double quotes in a statement is a text, and what the app wrote beside the error repeats the same statement.
 *
 * @internal
 */
final class MysqlErrors
{
    private const NAME = '/my_?sql|mariadb/i';

    /** How many errors and lines of the stack are read. */
    private const MAX = 100;

    /** @param array<array-key, mixed> $data */
    public static function isIn(array $data): bool
    {
        foreach ([$data, $data['error'] ?? null, $data['err'] ?? null, $data['extra'] ?? null] as $value) {
            if (self::isOne($value)) {
                return true;
            }
        }
        foreach (self::listOf(self::get($data['exception'] ?? null, 'values')) as $error) {
            if (self::isOne($error)) {
                return true;
            }
            foreach (self::listOf(self::get(self::get($error, 'stacktrace'), 'frames')) as $frame) {
                if (self::isNamed(self::get($frame, 'filename')) || self::isNamed(self::get($frame, 'module'))) {
                    return true;
                }
            }
        }

        return false;
    }

    /** Is it the error of a driver of MySQL: by its class, its code, or its number with its state? */
    public static function isOne(mixed $error): bool
    {
        if ($error instanceof \Throwable) {
            return self::isNamed(get_class($error)) || DriverText::isMysql($error->getMessage());
        }
        if (!is_array($error) && !$error instanceof \stdClass) {
            return false;
        }
        $has = static fn (string $name): mixed => self::get($error, $name) ?? self::get($error, 'error.' . $name);
        $code = $has('code');
        $stack = self::get($error, 'stack');

        return (is_string($code) && preg_match('/\AER_[A-Z]/', $code) === 1)
            || (is_int($has('errno')) && is_string($has('sqlState')))
            || self::isNamed(self::get($error, 'name')) || self::isNamed(self::get($error, 'type'))
            || (is_string($stack) && preg_match('~[\\\\/](?:mysql2?|mariadb)[\\\\/]~', $stack) === 1);
    }

    private static function isNamed(mixed $name): bool
    {
        return is_string($name) && preg_match(self::NAME, $name) === 1;
    }

    private static function get(mixed $value, string $name): mixed
    {
        return is_array($value) ? $value[$name] ?? null : ($value instanceof \stdClass ? $value->{$name} ?? null : null);
    }

    /** @return list<mixed> the last ones: in a stack, the ones nearest to where it broke */
    private static function listOf(mixed $list): array
    {
        return is_array($list) ? array_values(array_slice($list, -self::MAX)) : [];
    }
}
