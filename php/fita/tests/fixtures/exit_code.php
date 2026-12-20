<?php

declare(strict_types=1);

require __DIR__ . '/boot.php';

\FitaSh\Fita::info('exiting with ' . getenv('EXIT_CODE'));
exit((int) getenv('EXIT_CODE'));
