<?php

declare(strict_types=1);

namespace FitaSh\Laravel\Tests;

use FitaSh\Tests\Support\Ingest;
use FitaSh\Tests\Support\Php;
use FitaSh\Tests\Support\Points;
use PHPUnit\Framework\TestCase;

/**
 * The automatic registration on Laravel, in a real app (this directory) served by `php -S`, against the fake ingest:
 * the app has not a single line from Fita, only FITA_KEY in the environment.
 */
final class LaravelTest extends TestCase
{
    private const KEY = 'fita_br_sec_test1234567890';

    private Ingest $ingest;
    private string $app;
    private string $cache;

    /** @var resource|null */
    private $server = null;
    private int $port = 0;

    /** @var array<string, string> what the test adds to the app's environment */
    private array $extra = [];

    protected function setUp(): void
    {
        $this->app = dirname(__DIR__);
        foreach (['storage/logs', 'storage/framework/cache', 'storage/framework/sessions', 'storage/framework/views', 'bootstrap/cache'] as $dir) {
            @mkdir($this->app . '/' . $dir, 0777, true);
        }
        // the package manifest is built again, as after a composer install
        @unlink($this->app . '/bootstrap/cache/packages.php');
        @unlink($this->app . '/bootstrap/cache/services.php');
        @unlink($this->app . '/storage/logs/laravel.log');
        @unlink($this->app . '/storage/test.sqlite');
        touch($this->app . '/storage/test.sqlite');
        $this->cache = sys_get_temp_dir() . '/fita-test-laravel-' . bin2hex(random_bytes(6));
        $this->ingest = new Ingest();
    }

    protected function tearDown(): void
    {
        if ($this->server !== null) {
            proc_terminate($this->server);
            proc_close($this->server);
        }
        foreach ([...(glob($this->cache . '/*') ?: []), ...(glob($this->cache . '/.*') ?: [])] as $f) {
            if (is_file($f)) {
                unlink($f);
            }
        }
        @rmdir($this->cache);
    }

    /** @return array<string, string> */
    private function env(bool $withKey = true): array
    {
        $env = [
            'APP_KEY' => 'base64:' . base64_encode(str_repeat('k', 32)),
            'APP_ENV' => 'production',
            'APP_DEBUG' => 'false',
            'SESSION_DRIVER' => 'array',
            'CACHE_STORE' => 'array',
            'QUEUE_CONNECTION' => 'sync',
            'QUEUE_FAILED_DRIVER' => 'null',
            'DB_CONNECTION' => 'sqlite',
            'DB_DATABASE' => $this->app . '/storage/test.sqlite',
            'FITA_HOST' => $this->ingest->url,
            'FITA_TRACE_PROPAGATION_TARGETS' => '127.0.0.1',
            'TEST_ECHO' => $this->ingest->url,
            'TEST_FITA_CACHE' => $this->cache,
            'PATH' => (string) getenv('PATH'),
        ] + $this->extra;
        if ($withKey) {
            $env['FITA_KEY'] = self::KEY;
        }

        return $env;
    }

    /** @return array{status: int, body: string} */
    private function get(string $path, bool $withKey = true): array
    {
        if ($this->server === null) {
            $this->port = Ingest::freePort();
            $this->server = proc_open(
                [...Php::command(), '-d', 'display_errors=0', '-d', 'log_errors=0', '-S', '127.0.0.1:' . $this->port, $this->app . '/public/index.php'],
                [0 => ['file', '/dev/null', 'r'], 1 => ['file', '/dev/null', 'w'], 2 => ['file', '/dev/null', 'w']],
                $pipes,
                $this->app,
                $this->env($withKey),
            );
            for ($i = 0; $i < 100 && @fsockopen('127.0.0.1', $this->port) === false; $i++) {
                usleep(50000);
            }
        }
        $context = stream_context_create(['http' => ['ignore_errors' => true, 'timeout' => 20]]);
        $body = (string) @file_get_contents('http://127.0.0.1:' . $this->port . $path, false, $context);
        $status = 0;
        foreach ($http_response_header ?? [] as $line) {
            if (preg_match('#^HTTP/\S+\s+(\d{3})#', $line, $m) === 1) {
                $status = (int) $m[1];
            }
        }

        return ['status' => $status, 'body' => $body];
    }

    /** @return list<array<string, mixed>> */
    private function logs(): array
    {
        $out = [];
        foreach ($this->ingest->requests('/v1/logs') as $r) {
            array_push($out, ...json_decode($r['body'], true));
        }

        return $out;
    }

    /** @return list<array<string, mixed>> */
    private function spans(): array
    {
        $out = [];
        foreach ($this->ingest->requests('/v1/traces') as $r) {
            foreach (json_decode($r['body'], true)['resourceSpans'] as $rs) {
                foreach ($rs['scopeSpans'] as $ss) {
                    foreach ($ss['spans'] as $s) {
                        $s['attrs'] = array_column(array_map(static fn ($a) => ['k' => $a['key'], 'v' => array_values($a['value'])[0]], $s['attributes']), 'v', 'k');
                        $out[] = $s;
                    }
                }
            }
        }

        return $out;
    }

    /** @return array{code: int, out: string, err: string} */
    private function artisan(string $command): array
    {
        $process = proc_open(
            [...Php::command(), '-d', 'display_errors=stderr', $this->app . '/artisan', $command],
            [0 => ['file', '/dev/null', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']],
            $pipes,
            $this->app,
            $this->env(),
        );
        $out = (string) stream_get_contents($pipes[1]);
        $err = (string) stream_get_contents($pipes[2]);

        return ['code' => proc_close($process), 'out' => $out, 'err' => $err];
    }

    /** Closes the period of the pages, as a command of the app would. */
    private function metrics(): array
    {
        $close = proc_open(
            [...Php::command(), '-r', 'require ' . var_export($this->app . '/vendor/autoload.php', true) . '; FitaSh\\Fita::init(["cache_dir" => getenv("TEST_FITA_CACHE"), "env" => "production"]); exit(FitaSh\\Fita::close(5) ? 0 : 1);'],
            [1 => ['file', '/dev/null', 'w'], 2 => ['file', '/dev/null', 'w']],
            $pipes,
            $this->app,
            $this->env(),
        );
        self::assertSame(0, proc_close($close));

        return array_column($this->ingest->requests('/v1/metrics'), 'body');
    }

    public function testTheDurationOfTheRequestsGoesByThePatternOfTheRouteOnceAMinute(): void
    {
        foreach (['/shops/88231/registers/7', '/shops/88232/registers/8?token=x', '/crash', '/nothing/88233'] as $path) {
            $this->get($path);
        }
        self::assertSame([], $this->ingest->requests('/v1/metrics'), 'nothing is sent per request');
        $bodies = $this->metrics();
        self::assertSame(['GET - 404' => 1, 'GET /crash 500' => 1, 'GET /shops/{shop}/registers/{id} 201' => 2], Points::requests($bodies));
        self::assertEquals(2, Points::of($bodies, 'orders.viewed')[0]['asDouble']);
        self::assertStringNotContainsString('8823', Points::labels($bodies));
        foreach (Points::of($bodies, 'http.server.request.duration') as $p) {
            if (($p['labels']['http.route'] ?? '') === '/shops/{shop}/registers/{id}') {
                self::assertLessThan(3.0, $p['sum'], 'what runs after the response does not count');
            }
        }
    }

    /** @return list<array<string, mixed>> */
    private function errors(): array
    {
        return array_map(static fn (array $r): array => json_decode(explode("\n", $r['body'])[2], true), $this->ingest->requests('/api/1/envelope/'));
    }

    public function testLogGoesToFitaAndStillToTheFile(): void
    {
        $r = $this->get('/log');
        self::assertSame([200, 'ok'], [$r['status'], $r['body']]);
        $log = array_values(array_filter($this->logs(), static fn ($l) => $l['message'] === 'through Laravel Log'))[0] ?? null;
        self::assertNotNull($log, 'Log:: reached Fita');
        self::assertSame(['info', 7, '[redacted]', 'production'], [$log['level'], $log['order'], $log['password'], $log['logger']]);
        self::assertSame('production', $log['env']);
        self::assertStringContainsString('through Laravel Log', (string) file_get_contents($this->app . '/storage/logs/laravel.log'), 'and is still in the file');
    }

    public function testUncaughtErrorGoesOnceThroughLaravelsHandler(): void
    {
        $r = $this->get('/crash');
        self::assertSame(500, $r['status']);
        $errors = $this->errors();
        self::assertCount(1, $errors);
        $value = end($errors[0]['exception']['values']);
        self::assertSame(['broke on Laravel', ['type' => 'laravel', 'handled' => false]], [$value['value'], $value['mechanism']]);
        // Laravel still writes the error to the log, and that log is sent too, with the error as a field
        $log = array_values(array_filter($this->logs(), static fn ($l) => $l['message'] === 'broke on Laravel'))[0] ?? null;
        self::assertSame(['error', 'RuntimeException'], [$log['level'] ?? null, $log['error']['name'] ?? null]);
    }

    public function testErrorTheAppSentAndRethrewGoesOnce(): void
    {
        self::assertSame(500, $this->get('/handled')['status']);
        $errors = $this->errors();
        self::assertCount(1, $errors);
        self::assertSame(['type' => 'generic', 'handled' => true], end($errors[0]['exception']['values'])['mechanism']);
    }

    public function testReportHelperGoesToFita(): void
    {
        self::assertSame(200, $this->get('/report')['status']);
        self::assertSame(['reported by the app'], array_map(static fn ($e) => end($e['exception']['values'])['value'], $this->errors()));
    }

    public function testAuthenticatedPersonGoesInTheLogs(): void
    {
        self::assertSame('ok', $this->get('/user')['body']);
        $log = array_values(array_filter($this->logs(), static fn ($l) => $l['message'] === 'with the user'))[0] ?? null;
        self::assertSame('42', $log['user_id'] ?? null);
    }

    public function testWithoutKeyTheAppWorksAndNothingIsSent(): void
    {
        self::assertSame('ok', $this->get('/log', false)['body']);
        self::assertSame(500, $this->get('/crash', false)['status']);
        self::assertSame([], $this->ingest->requests());
        self::assertStringContainsString('through Laravel Log', (string) file_get_contents($this->app . '/storage/logs/laravel.log'));
    }

    /** The command says it has dispatched and waits: what was collected has already been sent with the process alive. */
    private function artisanFlushes(string $command, string $message): void
    {
        $process = proc_open(
            [...Php::command(), '-d', 'display_errors=stderr', $this->app . '/artisan', $command],
            [0 => ['file', '/dev/null', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']],
            $pipes,
            $this->app,
            $this->env(),
        );
        try {
            $line = trim((string) fgets($pipes[1]));
            if ($line !== 'dispatched') {
                // stderr is only read here: read earlier, it waits for the process to end
                self::fail('the command did not dispatch: ' . $line . stream_get_contents($pipes[2]));
            }
            self::assertTrue(proc_get_status($process)['running'], 'the process is still waiting');
            self::assertContains($message, array_column($this->logs(), 'message'));
        } finally {
            proc_terminate($process);
            proc_close($process);
        }
    }

    public function testQueueJobFlushesAfterEachJob(): void
    {
        $this->artisanFlushes('fita:job', 'in the job');
    }

    public function testOctaneFlushesAfterEachRequest(): void
    {
        $this->artisanFlushes('fita:octane', 'in the Octane request');
    }

    public function testPlaceholderMessageDoesNotLeakTheSecret(): void
    {
        self::assertSame('ok', $this->get('/template')['body']);
        $log = array_values(array_filter($this->logs(), static fn ($l) => str_starts_with($l['message'], 'login of')))[0] ?? null;
        // Laravel's PsrLogMessageProcessor has already built the message with the raw value
        self::assertSame('login of ana with [redacted]', $log['message'] ?? null);
        self::assertStringNotContainsString('must-not-leak', (string) json_encode($this->ingest->requests()));
        self::assertStringContainsString('must-not-leak', (string) file_get_contents($this->app . '/storage/logs/laravel.log'), 'the app file belongs to the app');
    }

    /** With fita-sh/fita-tracing installed, tracing turns on automatically: not a single line in the app. */
    public function testTheRequestIsATraceWithRouteQueryAndOutgoingCalls(): void
    {
        self::assertSame('order 88231', $this->get('/orders/88231')['body']);
        $spans = $this->spans();
        $root = array_values(array_filter($spans, static fn ($s) => $s['kind'] === 2))[0] ?? null;
        self::assertNotNull($root, 'the request span arrived: ' . json_encode($spans));
        self::assertSame(['GET /orders/{id}', '/orders/{id}', '200'], [$root['name'], $root['attrs']['http.route'], $root['attrs']['http.response.status_code']]);
        $query = array_values(array_filter($spans, static fn ($s) => ($s['attrs']['db.system.name'] ?? null) === 'sqlite'))[0] ?? null;
        self::assertSame(['SELECT', 'select ? as order_id', $root['spanId']], [$query['name'] ?? null, $query['attrs']['db.query.text'] ?? null, $query['parentSpanId'] ?? null]);
        self::assertStringNotContainsString('88231', (string) json_encode([$query['name'], $query['attrs']]), 'the value in the query is not sent');
        $long = array_values(array_filter($spans, static fn ($s) => str_starts_with($s['attrs']['db.query.text'] ?? '', 'select ? /*?*/ as aaa')))[0] ?? null;
        self::assertStringEndsWith('a, ? as b', $long['attrs']['db.query.text'] ?? '', 'the values go away before the cut');
        $calls = array_values(array_filter($spans, static fn ($s) => $s['kind'] === 3 && isset($s['attrs']['url.full'])));
        self::assertCount(2, $calls);
        // the traceparent only goes to the target (127.0.0.1), with the id of the request's trace
        $to = $this->ingest->requests('/echo-target')[0]['headers'];
        $away = $this->ingest->requests('/echo-other')[0]['headers'];
        self::assertStringContainsString($root['traceId'], $to['traceparent'] ?? '');
        self::assertArrayNotHasKey('traceparent', $away);
    }

    public function testWithSampleRateZeroOnlyTheRequestWithErrorArrivesWhole(): void
    {
        $this->extra = ['FITA_SAMPLE_RATE' => '0'];
        self::assertSame('order 7', $this->get('/orders/7')['body']);
        self::assertSame([], $this->spans(), 'the request without an error was not sampled');
        self::assertSame(500, $this->get('/crash')['status']);
        $spans = $this->spans();
        self::assertNotSame([], $spans);
        self::assertCount(1, array_unique(array_column($spans, 'traceId')), 'a single trace, in full');
        $root = array_values(array_filter($spans, static fn ($s) => $s['kind'] === 2))[0];
        self::assertSame(['GET /crash', 2], [$root['name'], $root['status']['code']]);
    }

    public function testFailingJobOnSyncQueueIsOneErrorInsideTheJobsTrace(): void
    {
        $r = $this->artisan('fita:job-sync');
        self::assertSame(1, $r['code'], $r['err']);
        $errors = $this->errors();
        self::assertCount(1, $errors, 'the same error, through the job and the command, is sent once');
        self::assertSame('broke in the job', end($errors[0]['exception']['values'])['value']);
        $job = array_values(array_filter($this->spans(), static fn ($s) => $s['kind'] === 5))[0] ?? null;
        self::assertSame(['FitaFailingJob', 2], [$job['name'] ?? null, $job['status']['code'] ?? null]);
        self::assertSame($job['traceId'], $errors[0]['contexts']['trace']['trace_id'] ?? null);
    }

    public function testFailingJobInARealWorkerIsOneError(): void
    {
        $r = $this->artisan('fita:worker');
        self::assertSame(0, $r['code'], $r['err'] . $r['out']);
        self::assertStringContainsString('worked', $r['out']);
        $errors = $this->errors();
        self::assertCount(1, $errors);
        self::assertSame('broke in the job', end($errors[0]['exception']['values'])['value']);
        self::assertContains('inside the failing job', array_column($this->logs(), 'message'));
        self::assertSame(['inside the failing job'], array_column($errors[0]['breadcrumbs']['values'], 'message'));
    }

    public function testAJobContinuesTheTraceOfTheRequestThatDispatchedIt(): void
    {
        self::assertSame('ok', $this->get('/dispatch')['body']);
        $spans = $this->spans();
        $root = array_values(array_filter($spans, static fn ($s) => $s['kind'] === 2))[0] ?? null;
        $job = array_values(array_filter($spans, static fn ($s) => $s['kind'] === 5))[0] ?? null;
        self::assertNotNull($root);
        self::assertSame([$root['traceId'], $root['spanId']], [$job['traceId'] ?? null, $job['parentSpanId'] ?? null]);
        self::assertSame(['laravel', 'sync'], [$job['attrs']['messaging.system'], $job['attrs']['laravel.queue.connection']]);
    }

    public function testEachOctaneRequestHasItsOwnTracePersonAndDuration(): void
    {
        $r = $this->artisan('fita:octane-requests');
        self::assertSame(0, $r['code'], $r['err'] . $r['out']);
        $roots = array_values(array_filter($this->spans(), static fn ($s) => $s['kind'] === 2));
        self::assertSame([['PUT /orders/{id}', '202'], ['PUT /orders/{id}', '202']], array_map(static fn ($s) => [$s['name'], $s['attrs']['http.response.status_code']], $roots));
        self::assertNotSame($roots[0]['traceId'], $roots[1]['traceId']);
        $logs = array_values(array_filter($this->logs(), static fn ($l) => str_starts_with($l['message'], 'at /orders')));
        self::assertSame([['at /orders/1', '42'], ['at /orders/2', null]], array_map(static fn ($l) => [$l['message'], $l['user_id'] ?? null], $logs), 'the user does not carry over to the next one');
        self::assertSame(['PUT /orders/{id} 202' => 2], Points::requests(array_column($this->ingest->requests('/v1/metrics'), 'body')));
    }

    public function testTheQueriesAnAppLogsGoWithoutTheirValues(): void
    {
        self::assertSame(200, $this->get('/queries')['status']);
        $logs = $this->logs();
        self::assertCount(8, $logs);
        foreach ($logs as $log) {
            $text = (string) json_encode($log);
            self::assertDoesNotMatchRegularExpression('/ana@example|41771|must-not-leak/', $text);
            self::assertStringContainsString('sqlite_master where name = ', $text, 'the query stays');
        }
    }

    public function testTheErrorOfARequestCarriesItsStepsItsRouteAndNoValueOfTheRow(): void
    {
        self::assertSame(500, $this->get('/checkout/88231?token=must-not-leak')['status']);
        self::assertCount(1, $this->errors());
        [$event] = $this->errors();
        self::assertSame(['method' => 'GET', 'url' => '/checkout/{id}'], $event['request']);
        self::assertSame('42', $event['user']['id']);
        $steps = array_map(static fn (array $c): string => $c['message'] ?? $c['data']['method'] . ' ' . $c['data']['url'] . ' ' . $c['data']['status_code'], $event['breadcrumbs']['values']);
        self::assertSame(['cart opened', 'POST ' . $this->ingest->url . '/orders/[redacted] 202'], $steps, 'the job has its own steps, and the call goes once');
        self::assertSame(['23000', 'orders', 'email'], [$event['extra']['error.sqlState'], $event['extra']['error.table'], $event['extra']['error.column']]);
        $value = end($event['exception']['values']);
        self::assertStringContainsString('insert into orders values (?)', $value['value']);
        $track = json_decode($this->ingest->requests('/v1/events')[0]['body'], true)[0];
        self::assertSame(['checkout.started', '/checkout/{id}'], [$track['name'], $track['path']]);
        $job = array_values(array_filter($this->logs(), static fn ($l) => $l['message'] === 'in the job of the checkout'))[0];
        self::assertArrayNotHasKey('user_id', $job, 'the job starts from zero');
        $fita = array_filter($this->ingest->requests(), static fn (array $r): bool => !str_starts_with($r['path'], '/orders/'));
        $sent = implode("\n", array_column($fita, 'body'));
        self::assertStringNotContainsString('ana@example.com', $sent);
        self::assertStringNotContainsString('must-not-leak', $sent);
    }

    public function testTheSourceOfACachedRouteDoesNotLeaveAsTheNameOfItsFile(): void
    {
        $this->extra['APP_ROUTES_CACHE'] = $this->cache . '/routes.php';
        @mkdir($this->cache);
        self::assertSame(0, $this->artisan('route:cache')['code']);
        self::assertSame(500, $this->get('/typed-in-the-source')['status']);

        self::assertStringNotContainsString('must-not-leak', implode("\n", array_column($this->ingest->requests(), 'body')));
        $event = $this->errors()[0];
        $value = $event['exception']['values'][0];
        $frame = end($value['stacktrace']['frames']);
        self::assertSame(['laravel-serializable-closure', 'laravel-serializable-closure', 4, true], [$frame['filename'], $frame['abs_path'], $frame['lineno'], $frame['in_app']]);
        // before PHP 8.4 a closure has no file in its name
        self::assertStringContainsString(PHP_VERSION_ID >= 80400 ? '{closure:laravel-serializable-closure:2}' : '{closure}', $frame['function']);
        self::assertMatchesRegularExpression('/string given, called in laravel-serializable-closure on line 11\z/', $value['value']);
        $total = array_values(array_filter($this->logs(), static fn ($l) => str_starts_with($l['message'], 'the total')))[0];
        self::assertStringContainsString("\n#0 laravel-serializable-closure(6): ", $total['message']);
        self::assertStringContainsString("\n#0 laravel-serializable-closure(6): ", $total['error']['stack']);
        self::assertSame('"laravel-serializable-closure"', $total['json']);
        $events = array_merge(...array_column($this->spans(), 'events'));
        self::assertStringContainsString('laravel-serializable-closure', (string) json_encode($events));
    }

    public function testTheHealthProbeIsNotATraceAndItsLogStillGoes(): void
    {
        self::assertSame(503, $this->get('/healthz')['status']);
        self::assertSame([], $this->spans());
        self::assertArrayHasKey('trace_id', array_values(array_filter($this->logs(), static fn ($l) => $l['message'] === 'health probed'))[0] ?? []);

        $this->tearDown();
        $this->server = null;
        $this->setUp();
        $this->extra = ['FITA_TRACE_ROUTINE' => '1'];
        $this->get('/healthz');
        self::assertSame(['GET /healthz'], array_column($this->spans(), 'name'));
    }

    public function testEachTaskOfTheSchedulerStartsFromZeroAndIsASpan(): void
    {
        $r = $this->artisan('fita:schedule');
        self::assertSame(0, $r['code'], $r['err'] . $r['out']);
        $logs = array_column($this->logs(), null, 'message');
        self::assertSame('42', $logs['in the first task']['user_id']);
        self::assertArrayNotHasKey('user_id', $logs['in the second task']);
        $spans = array_column($this->spans(), null, 'name');
        self::assertSame([0, 2], [$spans['first']['status']['code'], $spans['second']['status']['code']]);
        self::assertNotSame($spans['first']['traceId'], $spans['second']['traceId']);
        self::assertCount(1, $this->errors());
        self::assertSame($spans['second']['traceId'], $this->errors()[0]['contexts']['trace']['trace_id']);
        self::assertSame(['in the second task'], array_column($this->errors()[0]['breadcrumbs']['values'], 'message'));
    }

    public function testAJobErrorTheAppDoesNotReportIsNotSent(): void
    {
        self::assertNotSame(0, $this->artisan('fita:job-ignored')['code']);
        self::assertSame([], $this->errors());
    }

    public function testTheNameOfTheAppIsTheServiceAndLogsAndTracesCanBeTurnedOff(): void
    {
        $this->extra = ['APP_NAME' => 'Shop of Ana', 'TEST_FITA_LOGS' => 'false', 'TEST_FITA_TRACING' => 'false'];
        self::assertSame(500, $this->get('/crash')['status']);
        self::assertSame('Shop of Ana', $this->errors()[0]['tags']['service']);
        self::assertSame([], $this->logs());
        self::assertSame([], $this->spans());
    }
}
