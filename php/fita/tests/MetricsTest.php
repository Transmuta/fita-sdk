<?php

declare(strict_types=1);

namespace FitaSh\Tests;

use FitaSh\Client;
use FitaSh\Fita;
use FitaSh\Internal\Metrics;
use FitaSh\Internal\MetricsFile;
use FitaSh\Internal\Redact;
use FitaSh\Tests\Support\Env;
use FitaSh\Tests\Support\FakeHttp;
use FitaSh\Tests\Support\Ingest;
use FitaSh\Tests\Support\Php;
use FitaSh\Tests\Support\Points;
use PHPUnit\Framework\TestCase;

/**
 * Metrics through the whole client: in a long-running process, totals in memory; on a page, totals on disk, with a
 * damaged file, a disk without permission, a stuck lock and several requests at the same time.
 */
final class MetricsTest extends TestCase
{
    use Env;

    private const KEY = 'fita_br_sec_test1234567890';

    private float $clock = 1_800_000_000.0;

    /** @var list<string> */
    private array $warnings = [];
    private FakeHttp $http;

    /** @param array<string, mixed> $options */
    private function client(string $mode = 'cli', array $options = []): Client
    {
        $this->http ??= new FakeHttp();
        $client = new Client([
            'http' => $this->http,
            'now' => fn (): float => $this->clock,
            'sleep' => function (float $s): void {
                $this->clock += $s;
            },
            'writer' => function (string $line): void {
                $this->warnings[] = $line;
            },
            'mode' => $mode,
        ]);
        $client->init($options + [
            'key' => self::KEY, 'host' => 'http://127.0.0.1:9', 'service' => 'shop', 'cache_dir' => $this->cacheDir,
            'php_errors' => false, 'capture_uncaught' => false, 'flush_on_exit' => false,
        ]);
        $this->clients[] = $client;

        return $client;
    }

    /** @return list<string> */
    private function bodies(): array
    {
        return array_map(static fn (array $r): string => (string) $r['body'], $this->http->to('/v1/metrics'));
    }

    /** A whole web request: a new client, the work and its end. */
    private function page(\Closure $work, array $options = []): void
    {
        $client = $this->client('web', $options);
        $client->beginRequest('GET', $this->clock - 0.2);
        $work($client);
        $client->endRequest(200);
        $client->endOfWork();
        $client->close(0.1);
    }

    private function file(string $suffix = 'sum'): string
    {
        $found = glob($this->cacheDir . '/metrics-*.' . $suffix) ?: [];
        self::assertCount(1, $found);

        return $found[0];
    }

    // ----- in a long-running process -----

    public function testAThousandCallsBecomeOnePointInDelta(): void
    {
        $c = $this->client('cli', ['release' => '2.14.1']);
        for ($i = 0; $i < 1000; $i++) {
            $c->metric('orders', 1, ['gateway' => 'pix'], 'counter');
        }
        self::assertTrue($c->flush());
        $request = $this->http->to('/v1/metrics')[0];
        self::assertSame('Bearer ' . self::KEY, $request['headers']['authorization']);
        $points = Points::of($this->bodies());
        self::assertCount(1, $points);
        $p = $points[0];
        self::assertEquals(['orders', 'sum', 1000, 1, true], [$p['name'], $p['kind'], $p['asDouble'], $p['aggregationTemporality'], $p['isMonotonic']]);
        self::assertSame(['gateway' => 'pix'], $p['labels']);
        self::assertSame('fita-sh.php', $p['scope']['name']);
        self::assertSame(['shop', 'production', '2.14.1'], [$p['resource']['service.name'], $p['resource']['deployment.environment.name'], $p['resource']['service.version']]);
        self::assertNotSame('', $p['resource']['host.name']);
        self::assertSame('1800000000000000000', $p['timeUnixNano']);
    }

    public function testTheMinuteClosesAloneAndTheEndOfAJobDoesNotCloseIt(): void
    {
        $c = $this->client();
        $c->metric('queue', 3);
        $c->endOfWork();
        self::assertSame([], $this->bodies(), 'one job per second would mean one point per second');
        $this->clock += 61;
        $c->metric('queue', 4);
        $c->endOfWork();
        $c->metric('orders', 2, type: 'counter');
        $c->close();
        self::assertEquals([['queue', 4], ['orders', 2]], array_map(static fn (array $p): array => [$p['name'], $p['asDouble']], Points::of($this->bodies())));
    }

    public function testItNeverThrowsAndSaysWhatDidNotGo(): void
    {
        (new Client())->metric('queue', 1);
        $c = $this->client();
        $c->metric('b', 'x');
        $c->metric(null, 1);
        $c->metric('c', NAN);
        $c->metric('d', 1, 'not an array', ['x'], 7);
        $c->metric('e', true);
        $c->flush();
        self::assertSame(['d'], array_column(Points::of($this->bodies()), 'name'));
        self::assertStringContainsString('"b" came without a number', implode("\n", $this->warnings));
        // the call through the class, with a named argument
        Fita::metric('queue', 1, type: 'counter');
    }

    public function testThePasswordDoesNotLeaveAndThePersonIsNotALabel(): void
    {
        $c = $this->client();
        $c->withUser('u_4932', fn () => $c->metric('logins', 1, ['password' => 'must-not-leak', 'customer' => '529.982.247-25', '404' => 'x']));
        $c->flush();
        self::assertEquals(['404' => 'x', 'customer' => '[redacted]', 'password' => '[redacted]'], Points::of($this->bodies())[0]['labels']);
        self::assertStringNotContainsString('must-not-leak', implode('', $this->bodies()));
    }

    public function testWhatTurnsOn(): void
    {
        foreach ([['metrics' => 'off'], ['key' => 'fita_br_pub_test1234567890'], ['env' => 'development']] as $options) {
            foreach (['cli', 'web'] as $mode) {
                $c = $this->client($mode, $options);
                $c->beginRequest('GET');
                $c->metric('queue', 1);
                $c->endRequest(200);
                $c->close();
            }
        }
        $this->clock += 120;
        $this->client('cli', ['env' => 'development'])->close();
        self::assertSame([], $this->bodies());
        self::assertStringContainsString('(development, not sent) 2 metrics', implode("\n", $this->warnings));
        putenv('FITA_METRICS=app');
        $this->page(fn (Client $c) => $c->metric('queue', 1), ['metrics' => 'all']);
        $this->client()->close();
        self::assertSame(['queue'], array_column(Points::of($this->bodies()), 'name'));
    }

    public function testInAFunctionTheNameOfTheMachineDoesNotGo(): void
    {
        putenv('AWS_LAMBDA_FUNCTION_NAME=charge');
        try {
            $c = $this->client();
            $c->metric('queue', 1);
            $c->close();
        } finally {
            putenv('AWS_LAMBDA_FUNCTION_NAME');
        }
        self::assertArrayNotHasKey('host.name', Points::of($this->bodies())[0]['resource']);
    }

    // ----- on a page -----

    public function testEachRequestSumsOnDiskAndTheOneThatFindsTheMinuteSendsIt(): void
    {
        for ($i = 0; $i < 10; $i++) {
            $this->page(function (Client $c) use ($i): void {
                $c->requestRoute('/orders/{id}');
                $c->metric('orders', 1, ['gateway' => 'pix'], 'counter');
                $c->metric('queue', $i);
                // an app that calls flush on every request does not send one point per request
                $c->flush();
            });
            $this->clock += 1;
        }
        self::assertSame([], $this->bodies());
        self::assertSame('0600', substr(sprintf('%o', fileperms($this->file())), -4));
        $this->clock += 55;
        // without a type: the one the metric already has on disk is used
        $this->page(fn (Client $c) => $c->metric('orders', 1, ['gateway' => 'pix']));
        self::assertCount(1, $this->bodies());
        $byName = array_column(Points::of($this->bodies()), null, 'name');
        self::assertEquals(11, $byName['orders']['asDouble']);
        self::assertSame('sum', $byName['orders']['kind']);
        self::assertEquals(9, $byName['queue']['asDouble']);
        self::assertSame(['GET - 200' => 1, 'GET /orders/{id} 200' => 10], Points::requests($this->bodies()));
        self::assertSame('1800000000000000000', $byName['orders']['startTimeUnixNano']);
        self::assertSame('1800000065000000000', $byName['orders']['timeUnixNano']);
        self::assertSame([], glob($this->cacheDir . '/metrics-*.sum*'), 'the period starts over empty');

        // and the next one starts from zero
        $this->page(fn (Client $c) => $c->metric('orders', 1));
        $this->client()->close();
        self::assertCount(2, $this->bodies());
        self::assertEquals(1, Points::of([$this->bodies()[1]], 'orders')[0]['asDouble']);
    }

    public function testASiteThatStoppedHasItsLastPeriodSentByAnyCommandWithTheTimeOfTheLastRequest(): void
    {
        $this->page(fn (Client $c) => $c->metric('queue', 7));
        $this->clock += 3600 * 5;
        $command = $this->client();
        $command->metric('cleanup', 1);
        $command->endOfWork();
        self::assertSame([], $this->bodies());
        $command->close();
        $points = array_column(Points::of($this->bodies()), null, 'name');
        self::assertSame('1800000000000000000', $points['queue']['timeUnixNano']);
        self::assertSame('1800018000000000000', $points['cleanup']['timeUnixNano']);
    }

    public function testTheOldVersionOfTheAppIsSentWithItsOwnNameAndItsFileLeavesTheDisk(): void
    {
        $this->page(fn (Client $c) => $c->metric('queue', 1), ['release' => 'v1']);
        $this->clock += 61;
        $this->page(fn (Client $c) => $c->metric('queue', 2), ['release' => 'v2']);
        $this->clock += 61;
        $this->page(fn (Client $c) => $c->metric('queue', 3), ['release' => 'v2']);
        $seen = array_map(static fn (array $p): array => [$p['resource']['service.version'], $p['asDouble']], Points::of($this->bodies(), 'queue'));
        sort($seen);
        self::assertEquals([['v1', 1], ['v2', 3]], $seen);
        foreach (glob($this->cacheDir . '/metrics-*') ?: [] as $f) {
            touch($f, (int) $this->clock - 7200);
        }
        $this->page(fn (Client $c) => $c->metric('queue', 4), ['release' => 'v2']);
        $this->clock += 61;
        $this->page(fn (Client $c) => $c->metric('queue', 5), ['release' => 'v2']);
        self::assertCount(1, glob($this->cacheDir . '/metrics-*.state') ?: []);
    }

    public function testTheCeilingOfSeriesLastsBetweenRequestsAndPeriods(): void
    {
        for ($i = 0; $i < 510; $i++) {
            $this->page(fn (Client $c) => $c->metric('logins', 1, ['user' => (string) $i], 'counter'), ['metrics' => 'app']);
        }
        $this->clock += 61;
        $this->page(fn (Client $c) => $c->metric('logins', 1, ['user' => 'new'], 'counter'), ['metrics' => 'app']);
        $points = Points::of($this->bodies());
        self::assertCount(501, $points);
        $rest = array_values(array_filter($points, static fn (array $p): bool => isset($p['labels']['otel.metric.overflow'])));
        self::assertEquals(11, $rest[0]['asDouble']);
        self::assertStringContainsString('"logins" went over the cap', implode("\n", $this->warnings));
        // the known series comes back, and the new one is still left out
        $this->page(fn (Client $c) => $c->metric('logins', 1, ['user' => '3'], 'counter'), ['metrics' => 'app']);
        $this->clock += 61;
        $this->page(fn (Client $c) => $c->metric('logins', 1, ['user' => 'other'], 'counter'), ['metrics' => 'app']);
        $labels = array_column(Points::of([$this->bodies()[count($this->bodies()) - 1]]), 'labels');
        sort($labels);
        self::assertSame([['otel.metric.overflow' => 'true'], ['user' => '3']], $labels);
    }

    public function testABusyPeriodIsSummedInPartsAndSentOnce(): void
    {
        $big = str_repeat('x', 190);
        $client = $this->client('web', ['metrics' => 'app']);
        for ($i = 0; $i < 12000; $i++) {
            $client->metric('orders', 1, ['a' => $big, 'i' => $i % 5], 'counter');
        }
        $client->endOfWork();
        self::assertSame([], $this->bodies());
        self::assertLessThan(1024 * 1024, array_sum(array_map('filesize', glob($this->cacheDir . '/metrics-*') ?: [])), 'what went over 1 MB became a total');
        $this->clock += 61;
        $client->metric('orders', 1, ['a' => $big, 'i' => 0], 'counter');
        $client->endOfWork();
        $points = Points::of($this->bodies());
        self::assertCount(5, $points);
        self::assertEquals(12001, array_sum(array_column($points, 'asDouble')));
        self::assertSame('1800000000000000000', $points[0]['startTimeUnixNano']);
    }

    public function testACorruptedFileLosesOnlyWhatCannotBeRead(): void
    {
        $count = fn (Client $c) => $c->metric('orders', 1, type: 'counter');
        $this->page($count);
        $this->page($count);
        // a process killed in the middle of the write: half a line, without its end
        file_put_contents($this->file(), '{"at":1800000000,"calls":[["orde', FILE_APPEND);
        $this->page($count);
        file_put_contents($this->file(), "\n" . '{"at":1,"calls":[["x",[["a"]],1],[7],["y",[],"z"],"w"]}' . "\n" . '[]' . "\n", FILE_APPEND);
        $this->clock += 61;
        $this->page($count);
        self::assertEquals(4, Points::of($this->bodies(), 'orders')[0]['asDouble']);
        self::assertStringContainsString('line(s) that could not be read', implode("\n", $this->warnings));

        // the whole file replaced with junk, and the state too: it starts over, and nothing reaches the app
        foreach (['sum' => random_bytes(20000), 'state' => '{"since":"yesterday","metrics":[[1,2],"x"],"current":7'] as $suffix => $junk) {
            file_put_contents(substr($this->file('state'), 0, -strlen('state')) . $suffix, $junk);
        }
        $this->page($count);
        self::assertEquals(5, array_sum(array_column(Points::of($this->bodies(), 'orders'), 'asDouble')), 'it closes now, with whatever could be read');
        $this->page($count);
        $this->client()->close();
        self::assertEquals(6, array_sum(array_column(Points::of($this->bodies(), 'orders'), 'asDouble')));
        self::assertStringNotContainsString('internal error', implode("\n", $this->warnings));
    }

    public function testADiskWithoutPermissionWarnsAndTheAppGoesOn(): void
    {
        if (function_exists('posix_geteuid') && posix_geteuid() === 0) {
            self::markTestSkipped('root writes to any file');
        }
        $this->page(fn (Client $c) => $c->metric('queue', 1));
        chmod($this->file(), 0000);
        $this->page(fn (Client $c) => $c->metric('queue', 2));
        self::assertStringContainsString('the metrics could not be written', implode("\n", $this->warnings));
        chmod($this->file(), 0600);

        // the whole directory without write access, and with no directory at all
        chmod((string) $this->cacheDir, 0500);
        $this->page(fn (Client $c) => $c->metric('queue', 3));
        chmod((string) $this->cacheDir, 0700);
        $this->page(fn (Client $c) => $c->metric('queue', 4), ['cache_dir' => false]);
        self::assertSame([], $this->bodies());
        self::assertStringNotContainsString('internal error', implode("\n", $this->warnings));
    }

    public function testAFullDiskKeepsWhatWasThere(): void
    {
        if (!is_writable('/dev/full')) {
            self::markTestSkipped('no /dev/full');
        }
        mkdir((string) $this->cacheDir, 0700);
        $warnings = [];
        $file = new MetricsFile((string) $this->cacheDir, 'x', ['service.name' => 'shop'], function (string $topic, string $m) use (&$warnings): void {
            $warnings[] = $topic;
        });
        $call = Metrics::call(new Redact(), static function (): void {}, 'queue', 1);
        $file->append([$call], 1.0);
        $path = $this->file();
        unlink($path);
        symlink('/dev/full', $path);
        self::assertFalse($file->append([$call], 2.0));
        unlink($path);
        self::assertSame(['metrics:disk'], $warnings);
    }

    public function testAProcessStuckWithTheLockDoesNotStopTheSite(): void
    {
        $this->page(fn (Client $c) => $c->metric('queue', 1));
        $held = fopen($this->file(), 'r+');
        self::assertTrue(flock($held, LOCK_EX));
        $started = microtime(true);
        $this->page(fn (Client $c) => $c->metric('queue', 2));
        self::assertLessThan(1.0, microtime(true) - $started);
        self::assertStringContainsString('locked by another process', implode("\n", $this->warnings));
        fclose($held);
    }

    public function testWithFitaDownThePeriodWaitsOnDiskWithItsOwnTime(): void
    {
        $this->page(fn (Client $c) => $c->metric('queue', 1));
        $this->clock += 61;
        $this->http->plan['/v1/metrics'] = array_fill(0, 5, ['status' => 503]);
        $this->page(fn (Client $c) => $c->metric('queue', 2));
        $at = Points::of([$this->bodies()[0]], 'queue')[0]['timeUnixNano'];
        self::assertNotSame([], glob($this->cacheDir . '/queue-*-metrics*.items*'));
        $this->http->plan = [];
        $this->clock += 600;
        $this->http->requests = [];
        $this->client()->close();
        self::assertSame($at, Points::of($this->bodies(), 'queue')[0]['timeUnixNano']);
        self::assertSame([], glob($this->cacheDir . '/queue-*-metrics*.items*'));
    }

    // ----- several real processes -----

    /** @param array<string, string> $env */
    private function serve(string $fixture, Ingest $ingest, int $workers, array $env = []): \Closure
    {
        $port = Ingest::freePort();
        $process = proc_open(
            [...Php::command(), '-d', 'display_errors=0', '-d', 'log_errors=0', '-S', '127.0.0.1:' . $port, __DIR__ . '/fixtures/' . $fixture],
            [0 => ['file', '/dev/null', 'r'], 1 => ['file', '/dev/null', 'w'], 2 => ['file', '/dev/null', 'w']],
            $pipes,
            null,
            $env + [
                'FITA_KEY' => self::KEY, 'FITA_HOST' => $ingest->url, 'FITA_SERVICE' => 'shop', 'FITA_TEST_CACHE' => (string) $this->cacheDir,
                'PHP_CLI_SERVER_WORKERS' => (string) $workers, 'PATH' => (string) getenv('PATH'),
            ],
        );
        for ($i = 0; $i < 100 && ($s = @fsockopen('127.0.0.1', $port)) === false; $i++) {
            usleep(50000);
        }
        if (isset($s) && is_resource($s)) {
            fclose($s);
        }

        return static function (?string $path) use ($port, $process): string {
            if ($path === null) {
                proc_terminate($process);
                proc_close($process);

                return '';
            }

            return 'http://127.0.0.1:' . $port . $path;
        };
    }

    public function testManyRequestsAtTheSameTimeInManyProcessesLoseNothing(): void
    {
        if (!function_exists('curl_multi_init') || DIRECTORY_SEPARATOR === '\\') {
            self::markTestSkipped('no curl, or no support for several processes in php -S');
        }
        $ingest = new Ingest();
        $at = $this->serve('metrics.php', $ingest, 8);
        $total = 600;
        $multi = curl_multi_init();
        $next = 0;
        $add = function () use (&$next, $total, $multi, $at): void {
            if ($next < $total) {
                $ch = curl_init($at($next % 10 === 0 ? '/crash' : '/orders/88231?queue=' . $next));
                curl_setopt_array($ch, [CURLOPT_RETURNTRANSFER => true, CURLOPT_TIMEOUT => 20]);
                curl_multi_add_handle($multi, $ch);
                $next++;
            }
        };
        for ($i = 0; $i < 32; $i++) {
            $add();
        }
        $ok = 0;
        do {
            curl_multi_exec($multi, $running);
            curl_multi_select($multi, 0.1);
            while (($info = curl_multi_info_read($multi)) !== false) {
                $ok += curl_multi_getcontent($info['handle']) === 'ok' ? 1 : 0;
                curl_multi_remove_handle($multi, $info['handle']);
                $add();
                $running = 1;
            }
        } while ($running > 0);
        self::assertSame($total, $ok);
        usleep(300000);
        $at(null);

        // the command closes the period of the pages
        $close = proc_open(
            [...Php::command(), '-r', 'require ' . var_export(__DIR__ . '/fixtures/boot.php', true) . '; exit(FitaSh\Fita::close(5) ? 0 : 1);'],
            [1 => ['pipe', 'w'], 2 => ['pipe', 'w']],
            $pipes,
            null,
            ['FITA_KEY' => self::KEY, 'FITA_HOST' => $ingest->url, 'FITA_SERVICE' => 'shop', 'FITA_TEST_CACHE' => (string) $this->cacheDir, 'PATH' => (string) getenv('PATH')],
        );
        $err = stream_get_contents($pipes[2]);
        self::assertSame(0, proc_close($close), (string) $err);
        $bodies = array_column($ingest->requests('/v1/metrics'), 'body');
        self::assertEquals($total, array_sum(array_column(Points::of($bodies, 'orders'), 'asDouble')));
        self::assertSame(['GET - 200' => 540, 'GET - 500' => 60], Points::requests($bodies));
        self::assertLessThanOrEqual(2, count($bodies), 'one send per period, not per request');
        self::assertStringNotContainsString('88231', Points::labels($bodies));
        self::assertStringNotContainsString('must-not-leak', implode('', $bodies));
    }
}
