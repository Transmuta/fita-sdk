<?php

// The scenario's request (e2e/README.md), served by `php -S`: the work of the user u_4932. Answers 502, with whatever
// did not go as expected in the body, for the scenario to check.
declare(strict_types=1);

require __DIR__ . '/vendor/autoload.php';

use FitaSh\Fita;
use FitaSh\Tracing\Tracing;
use OpenTelemetry\API\Globals;

final class GatewayError extends RuntimeException
{
}

// Nobody is sampled (sample_rate 0): this request's trace arrives in full because it had an error. init comes before
// start, so that its fraction already applies to the request span.
// token_count looks like a credential's name and isn't one: the app lets it through (contract/redact.json, version 2).
Fita::init(['sample_rate' => 0, 'redact' => ['allow' => ['token_count']]]);
Tracing::start();

$path = parse_url((string) ($_SERVER['REQUEST_URI'] ?? '/'), PHP_URL_PATH);

// the health probe, failing: even with an error, the routine does not become a trace (contract/routine.json)
if ($path === '/healthz') {
    Fita::info('health probed');
    http_response_code(503);
    header('content-type: application/json');
    echo json_encode(['problems' => []]);

    return;
}

// the request without an error: with a fraction of 0, it does not become a trace
if ($path === '/v1/stock') {
    Fita::info('stock checked');
    http_response_code(200);
    header('content-type: application/json');
    echo json_encode(['problems' => []]);

    return;
}

// the app's Monolog, with the processor that replaces {password} with the raw value: the password must not be sent
$logger = new Monolog\Logger('app');
$logger->pushProcessor(new Monolog\Processor\PsrLogMessageProcessor());
$logger->pushHandler(new FitaSh\Monolog\Handler());

$problems = [];
$expect = static function (string $what, mixed $got, mixed $want) use (&$problems): void {
    if ($got !== $want) {
        $problems[] = $what . ': got ' . var_export($got, true) . ', expected ' . var_export($want, true);
    }
};
$run = (string) getenv('FITA_RELEASE');

Fita::withUser('u_4932', static function () use ($expect, $run, $logger): void {
    $logger->info('login of {username} with {password}', ['username' => 'u_4932', 'password' => 'must-not-leak']);
    $expect('new-checkout', Fita::flag('new-checkout', false), true);
    $expect('internal-limit', Fita::flag('internal-limit', false), true);
    Fita::identify('u_4932', ['email' => 'ana@example.com', 'company' => 'Shop X']);
    Fita::track('purchased', ['revenue' => 129.9, 'order' => 88231]);
    Fita::info('charging order', ['order' => 88231, 'password' => 'must-not-leak', 'cpf' => '529.982.247-25',
        'prompt_tokens' => 812, 'hasPassword' => true, 'token_count' => 3, 'reset_token' => 482913]);
    // a structured logger's line: its own message, level and fields (contract/log-lines.json)
    $logger->info((string) json_encode(['message' => 'payment queued', 'severity' => 'warning', 'gateway' => 'pix']));
    // the log PHP already has: the notice from trigger_error, which also goes to the app's error log
    trigger_error('order 88231 confirmed', E_USER_NOTICE);
    // a span without an error, opened by the app's OpenTelemetry inside the request with an error: it has to arrive
    // along with it, with a fraction of 0
    Globals::tracerProvider()->getTracer('scenario')->spanBuilder('check stock')->startSpan()->end();
    try {
        try {
            throw new RuntimeException('database timeout');
        } catch (RuntimeException $cause) {
            throw new GatewayError('gateway down ' . $run, 0, $cause);
        }
    } catch (GatewayError $err) {
        $id = Fita::captureError($err, ['order' => 88231]);
        $expect('error id', is_string($id) && preg_match('/^[0-9a-f]{32}$/', $id) === 1, true);
    }
    // two calls become a single point, with the sum
    for ($i = 0; $i < 2; $i++) {
        Fita::metric('orders.paid', 1, ['gateway' => 'pix', 'password' => 'must-not-leak'], 'counter');
    }
    Fita::metric('queue.emails', 7);
    Fita::metric('charge.duration', 0.2, type: 'histogram', unit: 's');
});

http_response_code(502);
header('content-type: application/json');
echo json_encode(['problems' => $problems]);
