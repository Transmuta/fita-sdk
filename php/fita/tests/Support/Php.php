<?php

declare(strict_types=1);

namespace FitaSh\Tests\Support;

/**
 * The PHP of the processes the tests start: the same as this one, and with coverage measured inside it when the tests
 * are run by `scripts/coverage.php`. Much of the SDK only happens at the end of a process or on a served page, and
 * PHPUnit only measures its own process.
 */
final class Php
{
    /** @return list<string> the start of the command line */
    public static function command(): array
    {
        $dir = (string) getenv('FITA_COVERAGE');
        if ($dir === '') {
            return [PHP_BINARY];
        }
        $extension = (string) getenv('PCOV_SO');

        return [
            PHP_BINARY,
            ...($extension !== '' ? ['-d', 'extension=' . $extension] : []),
            '-d', 'pcov.enabled=1',
            '-d', 'pcov.directory=' . dirname(__DIR__, 3),
            '-d', 'fita.coverage=' . $dir,
            '-d', 'auto_prepend_file=' . __DIR__ . '/coverage.php',
        ];
    }
}
