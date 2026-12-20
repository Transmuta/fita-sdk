<?php

// Fita's configuration on Laravel (`php artisan vendor:publish --tag=fita-config` copies this file to
// config/fita.php). All you need is FITA_KEY in .env: the rest has defaults. Values go through the
// config, not straight from .env, so that they also work with `php artisan config:cache`.
return [
    // the project's secret key (fita_br_sec_…)
    'key' => env('FITA_KEY'),

    // the ingest host; without it, the one for the key's region
    'host' => env('FITA_HOST'),

    // the key's region (br, us or de); the key already says which one it is, and that is the one used
    'region' => env('FITA_REGION'),

    // without it: OTEL_SERVICE_NAME, APP_NAME (unless it is the "Laravel" of every new app) and the name
    // in composer.json
    'service' => env('FITA_SERVICE'),
    'env' => env('FITA_ENV', env('APP_ENV', 'production')),
    'release' => env('FITA_RELEASE'),

    // the minimum level of the logs that are sent: info in production, debug elsewhere
    'log_level' => env('FITA_LOG_LEVEL'),

    // the batch: ['interval' => 1.0, 'max_items' => 500, 'max_bytes' => 1048576] is both the default and the cap
    'batch' => null,

    // with fita-sh/fita-tracing: the fraction of requests that become traces (one with an error is always
    // sent in full), whether request tracing turns on automatically, and the hosts that receive the traceparent
    // in Http:: and Guzzle calls (the exact host, '*.example.com' or the beginning of a URL)
    'sample_rate' => env('FITA_SAMPLE_RATE'),
    'tracing' => true,
    'trace_propagation_targets' => array_values(array_filter(array_map('trim', explode(',', (string) env('FITA_TRACE_PROPAGATION_TARGETS', ''))))),

    // metrics: 'all' (the default) sends the ones from Fita::metric and the request duration; 'app', only
    // the ones from Fita::metric; 'off', none
    'metrics' => env('FITA_METRICS'),

    // the `fita` log channel, in the stack (`LOG_STACK`): Log:: keeps writing to the file too
    'logs' => true,

    // the errors that Laravel's exception handler reports
    'errors' => true,

    // the request's authenticated user, in the logs, errors and flags
    'user' => true,

    // what else to redact (see https://fita.sh/docs/sdk): ['fields' => [...], 'allow' => [...]]
    'redact' => [],

    // the directory for what is kept between requests; null uses the default, false turns it off
    'cache_dir' => null,
];
