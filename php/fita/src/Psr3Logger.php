<?php

declare(strict_types=1);

namespace FitaSh;

/**
 * The PSR-3 log that goes to Fita, for apps that already write through a `LoggerInterface` (Monolog on
 * Laravel and Symfony accepts a PSR-3 logger through `PsrHandler`).
 *
 * The package does not depend on `psr/log`: this class only implements `Psr\Log\LoggerInterface` when it
 * is installed in the app (and almost every framework app has it). The signatures, with no type on
 * `$level` and `$message` and with `: void`, fit versions 1, 2 and 3 of `psr/log`.
 *
 * ```php
 * $log = new \FitaSh\Psr3Logger('payments');
 * $log->info('order {order} confirmed', ['order' => 88231]);
 * ```
 */
if (interface_exists(\Psr\Log\LoggerInterface::class)) {
    final class Psr3Logger implements \Psr\Log\LoggerInterface
    {
        use Psr3LoggerMethods;
    }
} else {
    final class Psr3Logger
    {
        use Psr3LoggerMethods;
    }
}
