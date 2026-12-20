<?php

// The common start of the test processes: the package's autoload and an init with only the environment.
declare(strict_types=1);

require dirname(__DIR__, 2) . '/vendor/autoload.php';

\FitaSh\Fita::init(['cache_dir' => getenv('FITA_TEST_CACHE') ?: false]);
