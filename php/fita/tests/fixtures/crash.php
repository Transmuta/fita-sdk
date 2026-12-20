<?php

declare(strict_types=1);

require __DIR__ . '/boot.php';

\FitaSh\Fita::info('before the crash');

function process(string $password): void
{
    throw new TypeError('unhandled crash ' . getenv('FITA_RELEASE'));
}

process('secret-argument');
