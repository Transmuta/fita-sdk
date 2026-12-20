<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * Environment variables, wherever the app loads them from.
 *
 * `getenv` alone is not enough: Laravel's and Symfony's Dotenv write only to `$_ENV` and `$_SERVER`, and
 * PHP-FPM delivers its own through `$_SERVER`.
 *
 * @internal
 */
final class Env
{
    /** The value without surrounding spaces, or `null` if the variable does not exist or is blank. */
    public static function get(string $name): ?string
    {
        $value = getenv($name);
        if (!is_string($value) || trim($value) === '') {
            $value = $_ENV[$name] ?? $_SERVER[$name] ?? null;
        }

        return is_string($value) && trim($value) !== '' ? trim($value) : null;
    }
}
