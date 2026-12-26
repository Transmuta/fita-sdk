<?php

declare(strict_types=1);

namespace FitaSh\Tests;

use FitaSh\Client;
use FitaSh\Internal\Lane;
use FitaSh\Internal\Routine;
use FitaSh\Tests\Support\Contract;
use FitaSh\Tests\Support\FakeClient;
use FitaSh\Tests\Support\FakeHttp;
use FitaSh\Tests\Support\GroupError;
use FitaSh\Tests\Support\Ingest;
use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;

/** The options that decide what goes out: the burst cap, `ignore_errors`, the routine requests, heartbeats and the rest. */
final class RulesTest extends TestCase
{
    use Contract;
    use FakeClient;

    public function testABurstOfLogsStopsAtTheCapAndSaysHowManyItDropped(): void
    {
        $c = $this->client(['burst' => ['max' => 2, 'period' => 5]]);
        for ($i = 0; $i < 5; $i++) {
            $c->info('flood ' . $i);
        }
        $c->warn('apart');
        $c->flush();
        self::assertSame(['flood 0', 'flood 1', 'apart', 'fita: 3 logs dropped by the burst cap'], array_column($this->http->items('/v1/logs'), 'message'));
        $said = $this->http->items('/v1/logs')[3];
        self::assertSame([3, 'warn', 'shop'], [$said['fita.dropped'], $said['level'], $said['service']]);
        self::assertTrue($this->warned('fita: 3 logs dropped by the burst cap'));
        // what a window dropped goes before the first log of the next one
        $c->info('dropped');
        $this->clock += 5;
        $c->info('next');
        $c->flush();
        self::assertSame(['fita: 1 logs dropped by the burst cap', 'next'], array_column(array_slice($this->http->items('/v1/logs'), 4), 'message'));
    }

    public function testTheBurstCapTurnedOffAndWrong(): void
    {
        $c = $this->client(['burst' => false]);
        for ($i = 0; $i < 10050; $i++) {
            $c->info('x');
        }
        $c->flush();
        self::assertCount(10050, $this->http->items('/v1/logs'));
        self::assertSame([], $this->warnings);
        foreach ([true, 5, ['max' => -1], ['max' => 5, 'time' => 1], ['period' => 0], ['period' => NAN]] as $wrong) {
            $this->warnings = [];
            $this->client(['burst' => $wrong, 'cache_dir' => false]);
            self::assertTrue($this->warned('burst must be false or'), var_export($wrong, true));
        }
    }

    public function testAnIgnoredErrorIsNotSent(): void
    {
        $c = $this->client(['ignore_errors' => ['Connection reset', ['regex' => '#^LogicException#']]]);
        self::assertNull($c->captureError(new \RuntimeException('Connection reset by peer')));
        self::assertNull($c->captureError(new \LogicException('anything')));
        self::assertIsString($c->captureError(new \RuntimeException('real')));
        $c->flush();
        self::assertCount(1, $this->http->to('/api/1/envelope/'));
    }

    public function testAGroupSendsTheErrorsInside(): void
    {
        $c = $this->client();
        $c->captureError(new GroupError('2 failed', [new \RuntimeException('one'), new \LogicException('two')]));
        $c->flush();
        $body = (string) $this->http->to('/api/1/envelope/')[0]['body'];
        self::assertStringContainsString('one', $body);
        self::assertStringContainsString('two', $body);
    }

    public function testAFloorAndACeilingForTheFlagsInterval(): void
    {
        foreach ([[0.1, 1.0], [7200, 3600.0], ['x', 30.0], [NAN, 30.0]] as [$option, $used]) {
            $this->warnings = [];
            $this->http = new FakeHttp();
            $c = $this->client(['flags_interval' => $option, 'cache_dir' => false]);
            $c->ready();
            self::assertTrue($this->warned('flags_interval'));
            $this->clock += $used * 0.85;
            $c->info('a call');
            self::assertCount(1, $this->http->to('/v1/flags/rules'), 'too soon');
            $this->clock += $used * 0.3;
            $c->info('a call');
            self::assertCount(2, $this->http->to('/v1/flags/rules'));
        }
        $this->warnings = [];
        $this->client(['flags_interval' => 1, 'cache_dir' => false]);
        self::assertSame([], $this->warnings);
    }

    /** @return iterable<string, array{string, mixed}> */
    public static function wrongTypes(): iterable
    {
        foreach (['service', 'env', 'release', 'host', 'log_level'] as $text) {
            yield $text => [$text, 7];
        }
        foreach (['enabled', 'php_errors', 'capture_uncaught', 'flush_on_exit', 'finish_request', 'trace_routine', 'ignore_static_assets'] as $switch) {
            yield $switch => [$switch, 'yes'];
        }
        yield 'before_send' => ['before_send', 'not a function'];
        yield 'buffer_bytes' => ['buffer_bytes', 0];
        yield 'cache_dir' => ['cache_dir', true];
        yield 'redact' => ['redact', 'cpf'];
        yield 'breadcrumbs' => ['breadcrumbs', 'full'];
        yield 'ignore_paths' => ['ignore_paths', '/health'];
        yield 'ignore_errors' => ['ignore_errors', 'boom'];
    }

    #[DataProvider('wrongTypes')]
    public function testAnOptionOfTheWrongTypeWarnsAndTheDefaultIsUsed(string $name, mixed $value): void
    {
        $c = new Client(['http' => new FakeHttp(), 'mode' => 'cli', 'writer' => function (string $line): void {
            $this->warnings[] = $line;
        }]);
        $given = [$name => $value];
        // a key of its own: what one run warned about stays in the default directory for the next
        $c->init($given + ['key' => 'fita_br_sec_' . bin2hex(random_bytes(8)), 'cache_dir' => $this->cacheDir, 'release' => 'v1',
            'php_errors' => false, 'capture_uncaught' => false, 'flush_on_exit' => false]);
        $c->close();
        self::assertTrue($this->warned($name . ' must be'), implode("\n", $this->warnings));
    }

    public function testWithoutAReleaseItWarnsOutsideDevelopmentOnceADay(): void
    {
        $this->client(['release' => null])->close();
        self::assertTrue($this->warned('no release: set FITA_RELEASE'));
        $this->warnings = [];
        $this->clock += 3600;
        $this->client(['release' => null]);
        self::assertSame([], $this->warnings, 'the next request, in the same day');
        $this->client(['release' => null, 'env' => 'development', 'cache_dir' => false]);
        self::assertFalse($this->warned('no release'));
    }

    public function testTheEnvironmentChoosesTheRoutine(): void
    {
        foreach (self::load('routine.json')['env'] as $case) {
            putenv('FITA_IGNORE_PATHS=' . $case['value']);
            $routine = $this->client(['cache_dir' => false])->routine();
            self::assertEquals(new Routine(Routine::paths($case['expected'])), $routine, $case['note']);
        }
        putenv('FITA_IGNORE_PATHS');
        foreach (self::load('static-assets.json')['env'] as $case) {
            putenv('FITA_IGNORE_STATIC_ASSETS=' . $case['value']);
            foreach ([true, false] as $code) {
                $covers = $this->client(['ignore_static_assets' => $code, 'cache_dir' => false])->routine()->covers('GET', '/a.css');
                self::assertSame($case['expected'] ?? $code, $covers, $case['note']);
            }
        }
        putenv('FITA_IGNORE_STATIC_ASSETS');
        self::assertFalse($this->client(['trace_routine' => true, 'cache_dir' => false])->routine()->covers('GET', '/healthz'));
        putenv('FITA_TRACE_ROUTINE=false');
        self::assertTrue($this->client(['trace_routine' => true, 'cache_dir' => false])->routine()->covers('GET', '/healthz'));
        self::assertTrue($this->client(['ignore_paths' => ['internal/ping'], 'cache_dir' => false])->routine()->covers('GET', '/internal/ping/'));
    }

    public function testTheRoutineIsNotMeasured(): void
    {
        $c = $this->client([], 'web');
        foreach (['/healthz', '/build/app.js', '/orders/7'] as $path) {
            $c->beginRequest('GET', null, $path);
            $c->requestRoute('/route' . $path);
            $c->endRequest(200);
        }
        $c->close();
        $this->client()->close();
        $sent = implode('', array_column($this->http->to('/v1/metrics'), 'body'));
        self::assertStringContainsString('/route/orders/7', $sent);
        self::assertStringNotContainsString('healthz', $sent);
        self::assertStringNotContainsString('app.js', $sent);
    }

    public function testALineOfJsonFromALoggerBecomesItsLog(): void
    {
        $c = $this->client();
        $line = '{"message":"payment queued","severity":"warning","gateway":"pix","password":"x"}';
        $c->logAs('info', $line, ['channel' => 'app'], 'monolog');
        $c->info($line);
        $c->flush();
        [$read, $kept] = $this->http->items('/v1/logs');
        self::assertSame(['payment queued', 'warn', 'pix', 'app', '[redacted]'], [$read['message'], $read['level'], $read['gateway'], $read['channel'], $read['password']]);
        self::assertArrayNotHasKey('gateway', $kept, 'what the app gave to Fita::info is its message');
    }

    public function testHeartbeats(): void
    {
        $c = $this->client();
        $c->heartbeat('nightly', 'ok', 1.5);
        self::assertSame(3, $c->withHeartbeat('nightly', static fn (): int => 3));
        try {
            $c->withHeartbeat('nightly', static fn () => throw new \RuntimeException('failed'));
            self::fail('the error belongs to the app');
        } catch (\RuntimeException $e) {
            self::assertSame('failed', $e->getMessage());
        }
        $c->heartbeat(str_repeat('a', 129));
        $c->flush();
        $bodies = array_map(static fn (array $r): array => json_decode(explode("\n", (string) $r['body'])[2], true), $this->http->to('/api/1/envelope/'));
        self::assertSame(['ok', 'ok', 'error'], array_column($bodies, 'status'));
        self::assertEquals(1.5, $bodies[0]['duration']);
        self::assertSame(['nightly', 'production', 'abc123'], [$bodies[0]['monitor_slug'], $bodies[0]['environment'], $bodies[0]['release']]);
        self::assertTrue($this->warned("heartbeat needs the heartbeat's slug"));
    }

    public function testAHeartbeatFollowsAPromise(): void
    {
        $promise = new class () {
            /** @var list<array{callable, callable}> */
            public array $waiting = [];

            public function then(callable $done, callable $failed): void
            {
                $this->waiting[] = [$done, $failed];
            }
        };
        $c = $this->client();
        self::assertSame($promise, $c->withHeartbeat('lazy', static fn () => $promise));
        $c->flush();
        self::assertSame([], $this->http->to('/api/1/envelope/'), 'it has not ended');
        $promise->waiting[0][1](new \RuntimeException('late'));
        $c->flush();
        self::assertStringContainsString('"status":"error"', (string) $this->http->to('/api/1/envelope/')[0]['body']);
    }

    public function testInDevelopmentAHeartbeatIsOnlyWritten(): void
    {
        $c = $this->client(['env' => 'development']);
        $c->heartbeat('nightly');
        $c->flush();
        self::assertSame([], $this->http->requests);
        self::assertTrue($this->warned('check-in nightly ok'));
    }

    public function testWithoutTheTracingPackageASpanOnlyRuns(): void
    {
        self::assertSame(3, $this->client()->span('work', static fn (): int => 3, ['n' => 1]));
    }

    public function testABurstOfErrorsArrivesBeforeTheEnd(): void
    {
        $contract = self::load('sending.json');
        self::assertSame($contract['errors_at_once'], Lane::ERRORS_AT_ONCE);
        $case = $contract['case'];
        $port = Ingest::freePort();
        $fita = proc_open([PHP_BINARY, '-n', __DIR__ . '/Support/slow-ingest.php', (string) $port, (string) ($case['answer_ms'] / 1000)], [1 => ['pipe', 'w']], $pipes);
        self::assertIsResource($fita);
        self::assertSame("up\n", fgets($pipes[1]));
        // on the web, nothing goes out before the end
        $c = new Client(['mode' => 'web', 'writer' => static function (): void {}]);
        $c->init(['key' => 'fita_br_sec_test1234567890', 'host' => 'http://127.0.0.1:' . $port, 'cache_dir' => $this->cacheDir, 'metrics' => 'off',
            'php_errors' => false, 'capture_uncaught' => false, 'flush_on_exit' => false]);
        for ($i = 0; $i < $case['errors']; $i++) {
            $c->captureError(new \RuntimeException('error ' . $i));
        }
        $start = microtime(true);
        $c->close();
        $took = microtime(true) - $start;
        proc_terminate($fita);
        self::assertCount($case['errors'], array_filter(explode("\n", (string) stream_get_contents($pipes[1])), static fn (string $l): bool => str_contains($l, '/api/1/envelope/')));
        proc_close($fita);
        self::assertLessThan($case['within_ms'] / 1000, $took);
    }

    public function testABurstOfErrorsInACommandDoesNotHoldItOneByOne(): void
    {
        $this->http = new FakeHttp();
        $this->http->parallel = true;
        $c = $this->client();
        for ($i = 0; $i < 45; $i++) {
            $c->captureError(new \RuntimeException('error ' . $i));
        }
        $c->close();
        self::assertSame([1, 20, 20, 4], array_map(
            static fn (array $paths): int => count(array_keys($paths, '/api/1/envelope/', true)),
            array_values(array_filter($this->http->rounds, static fn (array $paths): bool => in_array('/api/1/envelope/', $paths, true))),
        ));
    }

    public function testAfterAFailureASingleRequestAsksAndTheWaitGrowsOncePerFailure(): void
    {
        foreach (['cli', 'web'] as $mode) {
            $this->http = new FakeHttp();
            $this->http->parallel = true;
            $this->http->plan['/api/1/envelope/'] = array_fill(0, 22, ['status' => 503]);
            $c = $this->client(['metrics' => 'off', 'cache_dir' => $this->cacheDir . $mode], $mode);
            $c->ready();
            for ($i = 0; $i < 30; $i++) {
                $c->captureError(new \RuntimeException('error ' . $i));
            }
            $send = function () use ($c): void {
                $c->endOfWork();
            };
            $send();
            $first = count($this->http->to('/api/1/envelope/'));
            self::assertContains($first, [1, 20, 21], $mode);
            $this->clock += 1.1;
            $send();
            self::assertCount($first + 1, $this->http->to('/api/1/envelope/'), $mode . ': one request alone, 1 s later');
            $this->clock += 1.1;
            $send();
            self::assertCount($first + 1, $this->http->to('/api/1/envelope/'), $mode . ': and now 2 s');
            $this->http->plan = [];
            $this->clock += 1;
            $send();
            $texts = array_map(static fn (array $r): string => json_decode(explode("\n", (string) $r['body'])[2], true)['exception']['values'][0]['value'], array_slice($this->http->to('/api/1/envelope/'), $first + 1));
            sort($texts);
            $all = array_map(static fn (int $i): string => 'error ' . $i, range(0, 29));
            sort($all);
            self::assertSame($all, $texts, $mode . ': all of them, once');
            array_map('unlink', glob($this->cacheDir . $mode . '/*') ?: []);
            @rmdir($this->cacheDir . $mode);
        }
    }
}
