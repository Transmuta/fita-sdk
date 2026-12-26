<?php

declare(strict_types=1);

namespace FitaSh\Tests;

use FitaSh\Client;
use FitaSh\Internal\Metrics;
use FitaSh\Internal\MetricsFile;
use FitaSh\Internal\Redact;
use FitaSh\Internal\Spool;
use FitaSh\Internal\Store;
use FitaSh\Tests\Support\Env;
use FitaSh\Tests\Support\FakeHttp;
use FitaSh\Tests\Support\Ingest;
use FitaSh\Tests\Support\Php;
use FitaSh\Tests\Support\Points;
use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;

/**
 * Fita down, and the site up: at most one process waits for it, what was not sent stays on disk with a cap, and nothing
 * is lost with a process that dies halfway.
 */
final class OutageTest extends TestCase
{
    use Env;

    private const KEY = 'fita_br_sec_test1234567890';

    private float $clock = 1_800_000_000.0;

    /** @var list<string> */
    private array $warnings = [];

    /** @param array<string, mixed> $options */
    private function page(FakeHttp $http, string $message, array $options = []): Client
    {
        $client = new Client([
            'http' => $http,
            'now' => fn (): float => $this->clock,
            'sleep' => fn (float $s) => self::fail('nobody waits holding a process of the site'),
            'writer' => function (string $line): void {
                $this->warnings[] = $line;
            },
            'mode' => 'web',
        ]);
        $client->init($options + [
            'key' => self::KEY, 'host' => 'http://127.0.0.1:9', 'cache_dir' => $this->cacheDir, 'metrics' => 'off',
            'php_errors' => false, 'capture_uncaught' => false, 'flush_on_exit' => false,
        ]);
        $client->info($message);

        return $client;
    }

    private static function down(int $status = 0): FakeHttp
    {
        $http = new FakeHttp();
        $http->parallel = true;
        foreach (['/v1/logs', '/v1/events', '/api/1/envelope/'] as $path) {
            $http->plan[$path] = array_fill(0, 1000, ['status' => $status]);
        }

        return $http;
    }

    /** @return iterable<string, array{int}> */
    public static function failures(): iterable
    {
        yield 'nobody answers' => [0];
        yield 'answers 500' => [500];
        yield 'answers 429' => [429];
    }

    public function testWithFitaSilentACallOfAWorkerWaitsForOneAnswerOnly(): void
    {
        $http = new FakeHttp();
        $http->onRequest = function (): void {
            $this->clock += 2.0;
        };
        $http->plan = ['/v1/logs' => array_fill(0, 9, ['status' => 0]), '/v1/flags/rules' => array_fill(0, 9, ['status' => 0])];
        $client = new Client(['http' => $http, 'now' => fn (): float => $this->clock, 'mode' => 'cli', 'writer' => static fn () => null]);
        $client->init(['key' => 'fita_br_sec_test1234567890', 'host' => 'http://127.0.0.1:9', 'release' => 'r1', 'cache_dir' => false, 'flush_on_exit' => false, 'php_errors' => false, 'capture_uncaught' => false, 'flags_interval' => 1]);
        $client->info('one');
        $this->clock += 1.5;
        $before = count($http->requests);
        $client->info('two');
        self::assertSame(['/v1/logs'], array_map(static fn (array $r): mixed => parse_url($r['url'], PHP_URL_PATH), array_slice($http->requests, $before)));
    }

    #[DataProvider('failures')]
    public function testOnlyOneRequestInEachWaitTouchesTheNetwork(int $status): void
    {
        $http = self::down($status);
        // a minute of site, 10 requests per second
        for ($i = 0; $i < 600; $i++) {
            $this->page($http, 'line ' . $i)->endOfWork();
            $this->clock += 0.1;
        }
        // on the failure, and then at 1 s, 2 s, 4 s, 8 s, 16 s
        self::assertCount(6, $http->requests);
        // the first one waits the usual time to open the connection; the others are a probe, and wait less. The answer
        // has the same timeout: if Fita stores the data and is slow, it would count it again on every attempt
        self::assertSame([1.0, 0.5, 0.5], array_column(array_slice($http->requests, 0, 3), 'connect'));
        self::assertSame([2.0, 2.0, 2.0], array_column(array_slice($http->requests, 0, 3), 'timeout'));

        // it comes back: the first attempt takes everything, in order, and the site no longer waits
        $this->clock += 60;
        $up = new FakeHttp();
        $this->page($up, 'back again')->endOfWork();
        $messages = array_column($up->items('/v1/logs'), 'message');
        self::assertCount(601, $messages);
        self::assertSame(['line 0', 'back again'], [$messages[0], $messages[600]]);
        $this->page($up, 'normal')->endOfWork();
        self::assertSame('normal', array_column($up->items('/v1/logs'), 'message')[601]);
        self::assertSame(1.0, $up->requests[count($up->requests) - 1]['connect']);
    }

    public function testWhileOneSendsTheOthersOnlyWriteAndItTakesTheirsToo(): void
    {
        $http = new FakeHttp();
        $http->parallel = true;
        $seen = [];
        $http->onRequest = function () use ($http, &$seen): void {
            if (count($seen) < 3) {
                // another request ends while this one waits for Fita's answer
                $before = count($http->requests);
                $seen[] = $before;
                $this->page($http, 'other ' . $before)->endOfWork();
                self::assertCount($before, $http->requests, 'the other one did not touch the network');
            }
        };
        self::assertTrue($this->page($http, 'first')->endOfWork());
        self::assertSame(['first', 'other 1', 'other 2', 'other 3'], array_column($http->items('/v1/logs'), 'message'));
        self::assertSame([], glob($this->cacheDir . '/queue-*.items*'));
    }

    public function testTheLimitOfOneQueueDoesNotHoldTheOthers(): void
    {
        $http = new FakeHttp();
        $http->parallel = true;
        $http->plan['/v1/logs'] = array_fill(0, 10, ['status' => 429, 'headers' => ['retry-after' => '300']]);
        $this->page($http, 'a')->endOfWork();
        $this->clock += 1;
        $c = $this->page($http, 'b');
        $c->captureError(new \RuntimeException('urgent'));
        $c->endOfWork();
        self::assertCount(1, $http->to('/v1/logs'));
        self::assertCount(1, $http->to('/api/1/envelope/'), 'the error does not wait for the limit on the logs');
    }

    public function testOneSlowQueueDoesNotMeanFitaIsDown(): void
    {
        $http = new FakeHttp();
        $http->parallel = true;
        // the traces timed out, and the logs were accepted in the same round
        $http->plan['/v1/traces'] = [['status' => 0]];
        $c = $this->page($http, 'a');
        $c->pushSpans(['resource' => ['attributes' => []], 'scopeSpans' => []]);
        $c->endOfWork();
        $this->page($http, 'b')->endOfWork();
        self::assertSame(['a', 'b'], array_column($http->items('/v1/logs'), 'message'));
        self::assertCount(1, $http->to('/v1/traces'));
    }

    public function testTheCloseOfACommandWaitsForWhatThePagesLeftAndSaysTheTruth(): void
    {
        $command = function (FakeHttp $http): Client {
            $c = new Client([
                'http' => $http, 'now' => fn (): float => $this->clock, 'writer' => static function (): void {}, 'mode' => 'cli',
                'sleep' => function (float $s): void {
                    $this->clock += $s;
                },
            ]);
            $c->init([
                'key' => self::KEY, 'host' => 'http://127.0.0.1:9', 'cache_dir' => $this->cacheDir,
                'php_errors' => false, 'capture_uncaught' => false, 'flush_on_exit' => false,
            ]);

            return $c;
        };
        $page = $this->page(self::down(), 'from the page', ['metrics' => 'all']);
        $page->metric('orders', 1, [], 'counter');
        $page->endOfWork();
        self::assertFalse($command(self::down())->close(0.5), 'there was no time, and it stayed on disk');
        $up = new FakeHttp();
        $up->parallel = true;
        self::assertTrue($command($up)->close(10));
        self::assertSame(['from the page'], array_column($up->items('/v1/logs'), 'message'));
        self::assertCount(1, $up->to('/v1/metrics'));
    }

    public function testTheDiskHasACeilingAndTheErrorsAreTheLastToGo(): void
    {
        $http = self::down();
        $big = str_repeat('x', 20000);
        for ($i = 0; $i < 900; $i++) {
            $c = $this->page($http, $big . $i);
            if ($i < 20) {
                $c->captureError(new \RuntimeException('error ' . $i));
            }
            $c->endOfWork();
            if ($i % 50 === 0) {
                self::assertLessThanOrEqual(10 * 1024 * 1024, array_sum(array_map('filesize', glob($this->cacheDir . '/*') ?: [])));
            }
        }
        self::assertLessThanOrEqual(10 * 1024 * 1024, array_sum(array_map('filesize', glob($this->cacheDir . '/*') ?: [])));
        self::assertStringContainsString('is full', implode("\n", $this->warnings));
        self::assertLessThan(60, count(glob($this->cacheDir . '/*') ?: []), 'few files, so that listing the directory stays cheap');
        $this->clock += 600;
        $up = new FakeHttp();
        $up->parallel = true;
        $this->page($up, 'back again')->endOfWork(60);
        self::assertCount(20, $up->to('/api/1/envelope/'));
        $messages = array_column($up->items('/v1/logs'), 'message');
        self::assertSame(['back again', $big . '899'], [end($messages), $messages[count($messages) - 2]]);
        self::assertGreaterThan(250, count($messages));
    }

    public function testAProcessThatDiesWhileSendingLosesNothing(): void
    {
        $store = new Store('x', $this->cacheDir);
        $spool = new Spool($store, 10 * 1024 * 1024);
        $envelope = "{\"a\":1}\n{\"b\":2}\n{\"c\":\"ç\"}\n"; // the ç, for a character of more than one byte
        self::assertSame(0, $spool->append('logs', ['{"n":1}', '{"n":2}']) + $spool->append('errors', [$envelope]));
        self::assertTrue($spool->lock());
        self::assertSame(['{"n":1}', '{"n":2}'], $spool->take(['logs'])['logs']['items']);
        // it died here, with the file in hand and half a line from another process
        $spool->unlock();
        file_put_contents(glob($this->cacheDir . '/queue-*-logs.items')[0] ?? $this->cacheDir . '/queue-' . $store->scope() . '-logs.items', '{"n":3}' . "\n" . '{"n":');
        $spool->append('logs', ['{"n":4}']);
        $next = new Spool($store, 10 * 1024 * 1024);
        $taken = $next->take($next->open(0.0));
        self::assertSame(['{"n":1}', '{"n":2}', '{"n":3}', '{"n":4}'], $taken['logs']['items']);
        self::assertSame([$envelope], $taken['errors']['items']);
        // a part went out: the other comes back, and only it
        $next->putBack($taken['logs']['files'], ['{"n":4}'], false);
        $next->done($taken['errors']['files']);
        self::assertSame(['{"n":4}'], $next->take(['logs', 'errors'])['logs']['items']);
    }

    public function testThePeriodOfTheMetricsOnlyLeavesItsFileAfterItIsInTheQueue(): void
    {
        mkdir((string) $this->cacheDir, 0700);
        $quiet = static function (): void {};
        $file = new MetricsFile((string) $this->cacheDir, 'x', ['service.name' => 'shop'], $quiet);
        $call = Metrics::call(new Redact(), $quiet, 'orders', 1, [], 'counter');
        $sum = static fn (array $period): float => array_sum(array_column($period['points'], 'value'));
        $got = [];
        $file->append([$call, $call], 1.0);
        // the process dies before the queue accepts; the queue does not accept (a full disk)
        try {
            $file->settle(70.0, false, static fn (array $p): bool => throw new \RuntimeException('died'));
        } catch (\RuntimeException) {
        }
        $file->append([$call], 71.0);
        $file->settle(72.0, false, static fn (array $p): bool => false);
        $file->settle(73.0, false, static function (array $p) use (&$got, $sum): bool {
            $got[] = $sum($p);

            return true;
        });
        self::assertSame([2.0], $got, 'the whole period, once');

        // it dies after delivering and writing the state, before deleting: it does not count again
        $file->append([$call], 74.0);
        $path = glob($this->cacheDir . '/metrics-*.sum')[0];
        $copy = file_get_contents($path);
        $keep = static function (array $p) use (&$got, $sum): bool {
            $got[] = $sum($p);

            return true;
        };
        $file->settle(200.0, false, $keep);
        file_put_contents($path . '.reading', $copy);
        $file->settle(201.0, false, $keep);
        self::assertSame([2.0, 2.0], $got);
        self::assertSame([], glob($this->cacheDir . '/metrics-*.sum*'));
    }

    public function testWithoutAnyMemoryBetweenRequestsEachOneWaitsLittle(): void
    {
        $http = self::down();
        $this->page($http, 'a', ['cache_dir' => false])->endOfWork();
        self::assertCount(1, $http->requests);
        self::assertLessThanOrEqual(0.5, $http->requests[0]['timeout']);
    }

    public function testAQueueWorkerDoesNotWaitForFitaAtTheEndOfEachJob(): void
    {
        $http = self::down();
        $worker = new Client([
            'http' => $http, 'now' => fn (): float => $this->clock, 'writer' => static function (): void {},
            'sleep' => fn (float $s) => self::fail('the job waited'), 'mode' => 'cli',
        ]);
        $worker->init([
            'key' => self::KEY, 'host' => 'http://127.0.0.1:9', 'cache_dir' => $this->cacheDir, 'metrics' => 'off',
            'php_errors' => false, 'capture_uncaught' => false, 'flush_on_exit' => false,
        ]);
        for ($i = 0; $i < 100; $i++) {
            $worker->info('job ' . $i);
            $worker->endOfWork();
            $this->clock += 0.1;
        }
        self::assertCount(4, $http->to('/v1/logs'), 'on the failure, and at 1 s, 2 s and 4 s');
    }

    public function testASlowFitaHoldsOneProcessAndTheSiteAnswers(): void
    {
        if (!function_exists('curl_multi_init') || DIRECTORY_SEPARATOR === '\\') {
            self::markTestSkipped('no curl, or no support for several processes in php -S');
        }
        $ingest = new Ingest([], 30.0);
        $port = Ingest::freePort();
        $server = proc_open(
            [...Php::command(), '-d', 'display_errors=0', '-d', 'log_errors=0', '-S', '127.0.0.1:' . $port, __DIR__ . '/fixtures/metrics.php'],
            [0 => ['file', '/dev/null', 'r'], 1 => ['file', '/dev/null', 'w'], 2 => ['file', '/dev/null', 'w']],
            $pipes,
            null,
            ['FITA_KEY' => self::KEY, 'FITA_HOST' => $ingest->url, 'FITA_TEST_CACHE' => (string) $this->cacheDir, 'FITA_TEST_LOG' => '1', 'PHP_CLI_SERVER_WORKERS' => '4', 'PATH' => (string) getenv('PATH')],
        );
        try {
            for ($i = 0; $i < 100 && @fsockopen('127.0.0.1', $port) === false; $i++) {
                usleep(50000);
            }
            $start = microtime(true);
            $ok = 0;
            for ($i = 0; $i < 100; $i++) {
                $ok += @file_get_contents('http://127.0.0.1:' . $port . '/') === 'ok' ? 1 : 0;
            }
            // one by one, each request that waited for Fita would take 2 s
            self::assertSame(100, $ok);
            self::assertLessThan(15.0, microtime(true) - $start);
        } finally {
            proc_terminate($server);
            proc_close($server);
        }
    }
}
