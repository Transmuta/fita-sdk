<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * What disappears in the redaction (a function, for example).
 *
 * @internal
 */
final class Missing
{
    private static ?Missing $instance = null;

    public static function get(): self
    {
        return self::$instance ??= new self();
    }
}
