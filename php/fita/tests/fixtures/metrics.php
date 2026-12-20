<?php

// A page that counts, served by several processes at the same time.
declare(strict_types=1);

require __DIR__ . '/boot.php';

use FitaSh\Fita;

if ($_SERVER['REQUEST_URI'] === '/crash') {
    http_response_code(500);
}
Fita::metric('orders', 1, ['gateway' => 'pix', 'password' => 'must-not-leak'], 'counter');
Fita::metric('queue', (int) ($_GET['queue'] ?? 0));
if (getenv('FITA_TEST_LOG') !== false) {
    Fita::info('a line');
}
echo 'ok';
