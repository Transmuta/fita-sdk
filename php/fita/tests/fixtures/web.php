<?php

// A page served by `php -S` (the cli-server SAPI, which lives one request at a time, like FPM).
declare(strict_types=1);

require __DIR__ . '/boot.php';

\FitaSh\Fita::withUser('u1', static function (): void {
    \FitaSh\Fita::info('on the page', ['order' => 7]);
    trigger_error('page warning', E_USER_WARNING);
});
http_response_code(502);
echo 'response';
