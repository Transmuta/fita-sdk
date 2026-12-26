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

    // the logs: at most this many in each period, with warnings and errors counted apart; false turns the cap off
    'burst' => ['max' => 10000, 'period' => 5],

    // the batch: ['interval' => 1.0, 'max_items' => 500, 'max_bytes' => 1048576] is both the default and the cap
    'batch' => null,

    // with fita-sh/fita-tracing: the fraction of requests that become traces (one with an error is always
    // sent in full), whether request tracing turns on automatically, and the hosts that receive the traceparent
    // in Http:: and Guzzle calls (the exact host, '*.example.com' or the beginning of a URL)
    'sample_rate' => env('FITA_SAMPLE_RATE'),
    'tracing' => true,
    'trace_propagation_targets' => array_values(array_filter(array_map('trim', explode(',', (string) env('FITA_TRACE_PROPAGATION_TARGETS', ''))))),

    // the requests nobody is behind, which become neither a trace nor a metric: the health probe and the metrics
    // scrape (/health, /healthz, /ready, /readyz, /livez, /metrics, and yours here) and the static files.
    // trace_routine keeps the first ones, and ignore_static_assets => false keeps the files
    'ignore_paths' => array_values(array_filter(array_map('trim', explode(',', (string) env('FITA_IGNORE_PATHS', ''))))),
    'trace_routine' => env('FITA_TRACE_ROUTINE', false),
    'ignore_static_assets' => env('FITA_IGNORE_STATIC_ASSETS', true),

    // metrics: 'all' (the default) sends the ones from Fita::metric and the request duration; 'app', only
    // the ones from Fita::metric; 'off', none
    'metrics' => env('FITA_METRICS'),

    // the `fita` log channel, in the stack (`LOG_STACK`): Log:: keeps writing to the file too
    'logs' => true,

    // the errors that Laravel's exception handler reports
    'errors' => true,

    // the errors that are not sent: a piece of the text ("Type: message") or ['regex' => '#...#']
    'ignore_errors' => [],

    // the request's last steps (logs and calls) in its error; ['full_paths' => true] keeps the whole path of each
    // call's address, and false turns them off
    'breadcrumbs' => true,

    // the request's authenticated user, in the logs, errors and flags
    'user' => true,

    // the user's properties that Fita::identify also sends (the others only decide flags)
    'keep_properties' => [],

    // how often the flag rules are refreshed, in seconds (1 to 3600)
    'flags_interval' => 30,

    // what else to redact (see https://fita.sh/docs/sdk): ['fields' => [...], 'allow' => [...]]
    'redact' => [],

    // the directory for what is kept between requests; null uses the default, false turns it off
    'cache_dir' => null,
];
