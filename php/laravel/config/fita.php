<?php

// The published config (`vendor:publish --tag=fita-config`), with the directory for what is kept between requests
// replaced by one just for the test, and what the test turns on and off.
return [
    'key' => env('FITA_KEY'),
    'host' => env('FITA_HOST'),
    'cache_dir' => env('TEST_FITA_CACHE', false),
    'logs' => env('TEST_FITA_LOGS', true),
    'tracing' => env('TEST_FITA_TRACING', true),
];
