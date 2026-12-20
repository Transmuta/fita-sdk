<?php

// A page as on PHP-FPM, which delivers the response before the process ends: the function is a fake, and notes in
// FITA_TEST_ORDER how many requests Fita had already received at that moment.
declare(strict_types=1);

function note(string $line): void
{
    file_put_contents((string) getenv('FITA_TEST_ORDER'), $line . "\n", FILE_APPEND);
}

function fastcgi_finish_request(): bool
{
    note('response delivered, with ' . count(file((string) getenv('FITA_TEST_REQUESTS')) ?: []) . ' requests');

    return true;
}

require dirname(__DIR__, 2) . '/vendor/autoload.php';

\FitaSh\Fita::init(['cache_dir' => getenv('FITA_TEST_CACHE'), 'finish_request' => !isset($_GET['no'])]);
register_shutdown_function(static fn () => note('end of the app'));
\FitaSh\Fita::info('on the page');
echo 'response';
