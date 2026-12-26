<?php

declare(strict_types=1);

namespace FitaSh\Tests\Support;

/** An error with whatever a driver puts on it, as public properties. */
#[\AllowDynamicProperties]
final class DriverError extends \RuntimeException
{
    /** @param array<string, mixed> $given */
    public function __construct(array $given, ?\Throwable $previous = null)
    {
        parent::__construct('the driver failed', 0, $previous);
        // PDO puts text in the code too
        $this->code = $given['code'] ?? 0;
        unset($given['code']);
        foreach ($given as $name => $value) {
            $this->{$name} = $value;
        }
    }
}
