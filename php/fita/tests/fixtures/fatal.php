<?php

declare(strict_types=1);

require __DIR__ . '/boot.php';

ini_set('memory_limit', '16M');
$s = [];
while (true) {
    $s[] = str_repeat('x', 1024 * 1024);
}
