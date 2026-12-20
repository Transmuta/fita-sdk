<?php

declare(strict_types=1);

namespace FitaSh\Tests;

use FitaSh\Client;
use FitaSh\Internal\Metrics;
use FitaSh\Internal\MetricsFile;
use FitaSh\Internal\Redact;
use FitaSh\Internal\Spool;
use FitaSh\Internal\Store;
use FitaSh\Tests\Support\FakeClient;
use FitaSh\Tests\Support\FakeHttp;
use PHPUnit\Framework\TestCase;

/**
 * The queue and the metrics on disk when something goes wrong: a full disk, a stuck lock, a deadline that ends
 * halfway, and the command that waits for the page.
 */
final class DiskTest extends TestCase
{
    use FakeClient;

    private function spool(): Spool
    {
        return new Spool(new Store('x', $this->cacheDir, false), 10 * 1024 * 1024);
    }

    /** The Spool that the tests' client uses, seen by another process. */
    private function spoolOfTheClient(): Spool
    {
        return new Spool(new Store('fita_br_sec_test1234567890|http://127.0.0.1:9|production', $this->cacheDir, false), 10 * 1024 * 1024);
    }

    public function testAFullDiskLosesOnlyTheNewItemsAndSaysHowMany(): void
    {
        if (!is_writable('/dev/full')) {
            self::markTestSkipped('no /dev/full');
        }
        $c = $this->client([], 'web');
        $path = $this->cacheDir . '/queue-' . (new Store('fita_br_sec_test1234567890|http://127.0.0.1:9|production', $this->cacheDir, false))->scope() . '-logs.items';
        symlink('/dev/full', $path);
        $c->info('one');
        $c->info('two');
        $c->track('the rest carries on');
        $c->endOfWork();
        unlink($path);
        self::assertTrue($this->warned('could not be written: 2 items dropped'));
        self::assertSame(['the rest carries on'], array_column($this->http->items('/v1/events'), 'name'));
    }

    public function testAStuckLockIsNotWaitedFor(): void
    {
        $spool = $this->spool();
        $spool->append('logs', ['{"n":1}']);
        $held = fopen((glob($this->cacheDir . '/queue-*-logs.items') ?: [''])[0], 'r+');
        self::assertIsResource($held);
        self::assertTrue(flock($held, LOCK_EX));
        $start = microtime(true);
        self::assertSame(1, $spool->append('logs', ['{"n":2}']), 'the current one is lost');
        self::assertSame([], $spool->take(['logs']), 'and whoever sends moves on');
        self::assertLessThan(1.0, microtime(true) - $start);
        fclose($held);
        self::assertSame(['{"n":1}'], $spool->take(['logs'])['logs']['items']);
    }

    public function testAFileWithNothingReadableLeavesTheDisk(): void
    {
        $spool = $this->spool();
        $spool->append('logs', ['{"n":1}']);
        file_put_contents((glob($this->cacheDir . '/queue-*-logs.items') ?: [''])[0], "junk\n\"nor \n7\n");
        self::assertSame([], $spool->take(['logs']));
        self::assertSame([], glob($this->cacheDir . '/queue-*.items*'));
    }

    public function testWithoutTheFolderTheItemsAreCountedAsLost(): void
    {
        $spool = new Spool(new Store('x', false, false), 1024);
        self::assertSame(2, $spool->append('logs', ['{}', '{}']));
        self::assertFalse($spool->waiting());
        self::assertTrue($spool->lock(), 'there is nobody to share the turn with');
        $this->http = new FakeHttp();
        $this->http->plan['/v1/logs'] = [['status' => 0]];
        $c = $this->client(['cache_dir' => false], 'web');
        $c->info('lost');
        self::assertFalse($c->flush());
        self::assertTrue($this->warned('without the SDK directory nothing can be kept for later: 1 items dropped'));
    }

    public function testTheDeadlineInTheMiddleReturnsWhatIsLeftToTheDisk(): void
    {
        $this->http = new FakeHttp();
        $this->http->parallel = true;
        $this->http->onRequest = function (): void {
            // each request takes 0.3 s
            $this->clock += 0.3;
        };
        $c = $this->client(['batch' => ['max_items' => 1]], 'web');
        for ($i = 0; $i < 10; $i++) {
            $c->info('line ' . $i);
        }
        self::assertFalse($c->flush(1.0));
        self::assertCount(4, $this->http->to('/v1/logs'));
        $this->http->onRequest = null;
        $this->client([], 'web')->flush();
        self::assertSame(
            array_map(static fn (int $i): string => 'line ' . $i, range(0, 9)),
            array_column($this->http->items('/v1/logs'), 'message'),
            'each one once, and in order',
        );
    }

    public function testTheErrorsThatDidNotLeaveKeepTheirOrder(): void
    {
        $this->http = new FakeHttp();
        $this->http->parallel = true;
        $this->http->plan['/api/1/envelope/'] = [['status' => 202], ['status' => 503], ['status' => 503]];
        $c = $this->client([], 'web');
        foreach (['a', 'b', 'c'] as $name) {
            $c->captureError(new \RuntimeException($name));
        }
        self::assertFalse($c->flush());
        $this->clock += 2;
        self::assertTrue($c->flush());
        $sent = array_map(
            static fn (array $r): string => json_decode(explode("\n", (string) $r['body'])[2], true)['exception']['values'][0]['value'],
            $this->http->to('/api/1/envelope/'),
        );
        self::assertSame(['a', 'b', 'c', 'b', 'c'], $sent);
    }

    public function testACommandWaitsForThePageThatIsSending(): void
    {
        $this->client([], 'web')->info('from the page');
        $this->clients[0]->close(0.0);
        $page = $this->spoolOfTheClient();
        self::assertTrue($page->lock());
        $http = new FakeHttp();
        $waits = 0;
        $command = new Client([
            'http' => $http, 'mode' => 'cli', 'now' => fn (): float => $this->clock, 'writer' => static fn () => null,
            'sleep' => function (float $s) use ($page, &$waits): void {
                $this->clock += $s;
                if (++$waits === 3) {
                    $page->unlock();
                }
            },
        ]);
        $command->init(['key' => 'fita_br_sec_test1234567890', 'host' => 'http://127.0.0.1:9', 'cache_dir' => $this->cacheDir, 'metrics' => 'off', 'php_errors' => false, 'capture_uncaught' => false, 'flush_on_exit' => false]);
        self::assertTrue($command->close());
        self::assertSame(3, $waits);
        self::assertSame(['from the page'], array_column($http->items('/v1/logs'), 'message'));
    }

    public function testAMetricsFileThatNobodyClosesStopsGrowing(): void
    {
        mkdir((string) $this->cacheDir, 0700);
        $topics = [];
        $file = new MetricsFile((string) $this->cacheDir, 'x', ['service.name' => 'shop'], static function (string $topic) use (&$topics): void {
            $topics[] = $topic;
        });
        $call = Metrics::call(new Redact(), static fn () => null, 'queue', 1);
        self::assertNotNull($call);
        self::assertFalse($file->append([$call], 1.0));
        $path = (glob($this->cacheDir . '/metrics-*.sum') ?: [''])[0];
        $handle = fopen($path, 'r+');
        self::assertIsResource($handle);
        ftruncate($handle, 8 * 1024 * 1024 + 1);
        fclose($handle);
        self::assertTrue($file->append([$call], 2.0), 'and asks someone to close it');
        clearstatcache();
        self::assertSame(8 * 1024 * 1024 + 1, filesize($path));
        self::assertSame(['metrics:full'], $topics);
    }

    public function testOnlyOneProcessSumsTheMetricsFile(): void
    {
        mkdir((string) $this->cacheDir, 0700);
        $file = new MetricsFile((string) $this->cacheDir, 'x', ['service.name' => 'shop'], static fn () => null);
        $call = Metrics::call(new Redact(), static fn () => null, 'queue', 1);
        self::assertNotNull($call);
        $file->append([$call], 1.0);
        $state = fopen(substr((glob($this->cacheDir . '/metrics-*.sum') ?: [''])[0], 0, -strlen('sum')) . 'state', 'c+');
        self::assertIsResource($state);
        self::assertTrue(flock($state, LOCK_EX));
        $periods = 0;
        $deliver = static function () use (&$periods): bool {
            $periods++;

            return true;
        };
        $file->settle(100.0, false, $deliver);
        self::assertSame(0, $periods);
        fclose($state);
        $file->settle(100.0, false, $deliver);
        self::assertSame(1, $periods);
    }

    public function testInDevelopmentTheSpansAreOnlyWritten(): void
    {
        $c = $this->client(['env' => 'development']);
        $c->pushSpans(['scopeSpans' => []]);
        self::assertTrue($c->close());
        self::assertTrue($this->warned('(development, not sent) trace'));
        self::assertSame([], $this->http->requests);
    }

    public function testTheRefusalSaysTheCodeAndTheDateOfRetryAfterIsUnderstood(): void
    {
        $this->http = new FakeHttp();
        $this->http->plan['/v1/logs'] = [['status' => 413, 'body' => '{"error":{"code":"too_large"}}'], ['status' => 403, 'body' => 'not even JSON']];
        $c = $this->client();
        $c->info('large');
        $c->flush();
        $c->info('no plan');
        $c->flush();
        self::assertTrue($this->warned('logs: rejected (413 too_large). What was rejected is not sent again.'));
        self::assertTrue($this->warned('logs: rejected (http_403): the plan does not include the product'));
        $now = 1_800_000_000.0;
        self::assertSame(90.0, Client::retryAfter(gmdate('D, d M Y H:i:s', 1_800_000_090) . ' GMT', $now));
        self::assertSame(300.0, Client::retryAfter('86400', $now), 'at most 5 min');
        foreach ([null, ' ', 'soon', '-3', '0', gmdate('D, d M Y H:i:s', 1_799_999_000) . ' GMT'] as $header) {
            self::assertNull(Client::retryAfter($header, $now), var_export($header, true));
        }
    }
}
