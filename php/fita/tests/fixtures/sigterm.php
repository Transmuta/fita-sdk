<?php

declare(strict_types=1);

require __DIR__ . '/boot.php';

\FitaSh\Fita::info('before the signal');
echo "ready\n";
// work that only ends with the signal
for ($i = 0; $i < 100; $i++) {
    usleep(100000);
}
echo "it should not get here\n";
