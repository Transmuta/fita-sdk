<?php

// The error that escapes unhandled (e2e/README.md): the process exits as it would without the SDK (255 for PHP on the
// command line), and the error arrives.
declare(strict_types=1);

require __DIR__ . '/vendor/autoload.php';

\FitaSh\Fita::init();

function process(): void
{
    throw new TypeError('unhandled crash ' . getenv('FITA_RELEASE'));
}

process();
