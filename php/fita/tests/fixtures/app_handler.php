<?php

declare(strict_types=1);

set_exception_handler(static function (Throwable $e): void {
    fwrite(STDERR, 'handled by the app: ' . $e->getMessage() . "\n");
    exit(3);
});

require __DIR__ . '/boot.php';

throw new RuntimeException('the app decides');
