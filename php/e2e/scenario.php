<?php

// The end-to-end scenario (e2e/README.md), with the package installed and tracing on, as a customer's app would run it.
// Everything comes from the environment: FITA_KEY, FITA_HOST, FITA_SERVICE and FITA_RELEASE (the code of the run). The
// request is served by another process (`php -S`, one request at a time, like PHP-FPM), which reads the flag rules that
// this process fetched in `ready`.
declare(strict_types=1);

require __DIR__ . '/vendor/autoload.php';

use FitaSh\Fita;
use FitaSh\Tracing\Tracing;

$problems = [];
$expect = static function (string $what, mixed $got, mixed $want) use (&$problems): void {
    if ($got !== $want) {
        $problems[] = $what . ': got ' . var_export($got, true) . ', expected ' . var_export($want, true);
    }
};

Tracing::start();
Fita::init();

$expect('flag before the rules', Fita::flag('new-checkout', false), false);
$expect('ready', Fita::ready(5), true);

// the app's server, on a free port, with the same environment
$socket = stream_socket_server('tcp://127.0.0.1:0');
$name = (string) stream_socket_get_name($socket, false);
fclose($socket);
$port = (int) substr($name, strrpos($name, ':') + 1);
$log = tempnam(sys_get_temp_dir(), 'scenario-server');
$server = proc_open(
    [PHP_BINARY, '-d', 'display_errors=0', '-d', 'log_errors=1', '-d', 'error_log=', '-S', '127.0.0.1:' . $port, __DIR__ . '/app.php'],
    [0 => ['file', '/dev/null', 'r'], 1 => ['file', $log, 'w'], 2 => ['file', $log, 'a']],
    $pipes,
);
for ($i = 0; $i < 100 && @fsockopen('127.0.0.1', $port) === false; $i++) {
    usleep(50000);
}

// no proxy: the call is to the machine itself
$context = stream_context_create(['http' => ['ignore_errors' => true, 'timeout' => 15]]);
$call = static function (string $path) use ($context, $port, $log, &$problems): int {
    $body = @file_get_contents('http://127.0.0.1:' . $port . $path, false, $context);
    $status = 0;
    foreach (function_exists('http_get_last_response_headers') ? (http_get_last_response_headers() ?? []) : ($http_response_header ?? []) as $line) {
        if (preg_match('#^HTTP/\S+\s+(\d{3})#', $line, $m) === 1) {
            $status = (int) $m[1];
        }
    }
    $answer = json_decode((string) $body, true);
    if (!is_array($answer)) {
        $problems[] = 'the app did not answer: ' . var_export($body, true) . "\n" . file_get_contents($log);
    } else {
        array_push($problems, ...$answer['problems']);
    }

    return $status;
};
$expect('the request answered', $call('/v1/checkout?token=must-not-leak'), 502);
$expect('the health probe answered', $call('/healthz'), 503);
$expect('the request without an error answered', $call('/v1/stock'), 200);
proc_terminate($server);
proc_close($server);
@unlink($log);

// the pages' metrics add up on disk, and the command line's `close` sends them without waiting for the minute
$expect('close', Fita::close(10), true);

if ($problems !== []) {
    fwrite(STDERR, "the scenario failed:\n  " . implode("\n  ", $problems) . "\n");
    exit(2);
}
