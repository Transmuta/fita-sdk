<?php

declare(strict_types=1);

namespace FitaSh\Tests;

use FitaSh\Tests\Support\Ingest;
use FitaSh\Tests\Support\Php;
use PHPUnit\Framework\TestCase;

/**
 * The SDK in a real process, against a fake ingest: the unhandled error, the fatal error, the exit code, `SIGTERM`, the
 * served page and the 2 s timeout at the end.
 */
final class ProcessTest extends TestCase
{
    private const KEY = 'fita_br_sec_test1234567890';

    private string $cache;

    protected function setUp(): void
    {
        $this->cache = sys_get_temp_dir() . '/fita-test-proc-' . bin2hex(random_bytes(6));
    }

    protected function tearDown(): void
    {
        foreach ([...(glob($this->cache . '/*') ?: []), ...(glob($this->cache . '/.*') ?: [])] as $f) {
            if (is_file($f)) {
                unlink($f);
            }
        }
        if (is_dir($this->cache)) {
            rmdir($this->cache);
        }
    }

    /**
     * @param array<string, string> $env
     * @param array<string, string> $ini
     * @return array{code: int, out: string, err: string, seconds: float, signal: int}
     */
    private function spawn(string $fixture, Ingest $ingest, array $env = [], ?\Closure $whileRunning = null, array $ini = []): array
    {
        $start = microtime(true);
        $flags = [];
        foreach ($ini as $name => $value) {
            array_push($flags, '-d', $name . '=' . $value);
        }
        $process = proc_open(
            [...Php::command(), '-d', 'display_errors=0', '-d', 'log_errors=1', '-d', 'error_log=', '-d', 'error_reporting=-1', ...$flags, __DIR__ . '/fixtures/' . $fixture],
            [0 => ['file', '/dev/null', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']],
            $pipes,
            null,
            $env + [
                'FITA_KEY' => self::KEY,
                'FITA_HOST' => $ingest->url,
                'FITA_RELEASE' => 'test-run',
                'FITA_TEST_CACHE' => $this->cache,
                'PATH' => (string) getenv('PATH'),
            ],
        );
        self::assertIsResource($process);
        if ($whileRunning !== null) {
            $whileRunning($process, $pipes[1]);
        }
        $out = stream_get_contents($pipes[1]);
        $err = stream_get_contents($pipes[2]);
        $signal = 0;
        while (($status = proc_get_status($process))['running']) {
            usleep(10000);
        }
        if ($status['signaled']) {
            $signal = $status['termsig'];
        }
        proc_close($process);

        return ['code' => $status['exitcode'], 'out' => (string) $out, 'err' => (string) $err, 'seconds' => microtime(true) - $start, 'signal' => $signal];
    }

    /** @return array<string, mixed> */
    private static function event(array $request): array
    {
        return json_decode(explode("\n", $request['body'])[2], true);
    }

    public function testUncaughtErrorIsSentAndProcessEndsLikeWithoutTheSdk(): void
    {
        $ingest = new Ingest();
        $r = $this->spawn('crash.php', $ingest);
        self::assertSame(255, $r['code']);
        self::assertStringContainsString('PHP Fatal error:  Uncaught TypeError: unhandled crash test-run', $r['err']);
        $errors = $ingest->requests('/api/1/envelope/');
        self::assertCount(1, $errors, 'sent only once (and not again as a fatal error)');
        $event = self::event($errors[0]);
        self::assertSame('unhandled crash test-run', $event['exception']['values'][0]['value']);
        self::assertSame(['type' => 'set_exception_handler', 'handled' => false], $event['exception']['values'][0]['mechanism']);
        self::assertStringNotContainsString('secret-argument', $errors[0]['body']);
        self::assertCount(1, $ingest->requests('/v1/logs'));
    }

    public function testTheAppsExceptionHandlerDecides(): void
    {
        $ingest = new Ingest();
        $r = $this->spawn('app_handler.php', $ingest);
        self::assertSame(3, $r['code']);
        self::assertStringContainsString('handled by the app: the app decides', $r['err']);
        self::assertStringNotContainsString('Fatal', $r['err']);
        self::assertCount(1, $ingest->requests('/api/1/envelope/'));
    }

    public function testFatalErrorIsSentAtShutdown(): void
    {
        $ingest = new Ingest();
        $r = $this->spawn('fatal.php', $ingest);
        self::assertSame(255, $r['code']);
        self::assertStringContainsString('Allowed memory size', $r['err']);
        $errors = $ingest->requests('/api/1/envelope/');
        self::assertCount(1, $errors);
        $value = self::event($errors[0])['exception']['values'][0];
        self::assertSame('FatalError', $value['type']);
        self::assertStringStartsWith('Allowed memory size', $value['value']);
        self::assertSame(['type' => 'fatal_error', 'handled' => false], $value['mechanism']);
    }

    public function testExitCodeIsKeptAndQueueIsFlushed(): void
    {
        foreach (['0', '7'] as $code) {
            $ingest = new Ingest();
            $r = $this->spawn('exit_code.php', $ingest, ['EXIT_CODE' => $code]);
            self::assertSame((int) $code, $r['code']);
            self::assertSame('exiting with ' . $code, json_decode($ingest->requests('/v1/logs')[0]['body'], true)[0]['message']);
            self::assertSame('', $r['err']);
        }
    }

    public function testShutdownWaitsAtMostTwoSecondsAndKeepsTheRestOnDisk(): void
    {
        $ingest = new Ingest(['/v1/logs' => [['sleep' => 6, 'status' => 202]]]);
        $r = $this->spawn('exit_code.php', $ingest, ['EXIT_CODE' => '0']);
        self::assertSame(0, $r['code']);
        self::assertLessThan(3.5, $r['seconds']);
        self::assertNotEmpty(glob($this->cache . '/queue-*.items*'), 'the batch that was not sent stays for next time');
    }

    public function testWithCurlTheFourQueuesLeaveTogetherWithinTheTwoSeconds(): void
    {
        if (!function_exists('curl_multi_init')) {
            self::markTestSkipped('no curl extension');
        }
        // Fita only confirms what it has stored: each POST waits; one after another, the three queues at the end (on
        // the command line, the error goes out right away) would not fit in the 2 s. It is 0.7 s: three in a row go
        // over 2 s, and the two that the fake ingest sometimes serves in a row still fit with room to spare. When it
        // serves all three in a row, nobody would fit: that is why the best of three counts. An SDK that sent one
        // after another would not fit in any of them
        for ($i = 1; ; $i++) {
            $ingest = new Ingest([], 0.7);
            $r = $this->spawn('four_queues.php', $ingest, ['EXIT_CODE' => '0']);
            $left = glob($this->cache . '/queue-*.items*') ?: [];
            if ($left === [] || $i === 3) {
                break;
            }
            array_map('unlink', $left);
        }
        self::assertSame(0, $r['code']);
        foreach (['/v1/logs', '/api/1/envelope/', '/v1/events', '/v1/traces'] as $path) {
            self::assertCount(1, $ingest->requests($path), $path . ' was sent at the end of the process');
        }
        // they all arrived, and nothing was left on disk: they went out within the final 2 s timeout (one after
        // another, the last one would not fit and would go to disk)
        self::assertSame([], $left, 'nothing was left for next time');
        // the time of the whole process varies with the fake ingest (a `php -S` process sometimes serves two
        // requests in a row); here, only that it did not hang
        self::assertLessThan(6.0, $r['seconds']);
    }

    public function testWithoutCurlTheQueuesGoOneAfterTheOtherAndTheRestWaitsOnDisk(): void
    {
        // on the command line the error goes out right away; at the end, PHP streams send one request after
        // another, and the three queues left do not fit in the 2 s timeout. On a slow machine the logs complete
        // their 1 s before the end and go out with the error, and the two left do fit: that is why one of three
        // counts. Sending them together would leave nothing in any of them
        for ($i = 1; ; $i++) {
            $ingest = new Ingest([], 0.8);
            $r = $this->spawn('four_queues.php', $ingest, ['EXIT_CODE' => '0'], null, ['disable_functions' => 'curl_init,curl_multi_init']);
            $left = glob($this->cache . '/queue-*.items*') ?: [];
            if ($left !== [] || $i === 3) {
                break;
            }
        }
        self::assertSame(0, $r['code']);
        self::assertCount(1, $ingest->requests('/api/1/envelope/'));
        self::assertCount(1, $ingest->requests('/v1/logs'));
        self::assertNotEmpty($left, 'the rest stays for next time');
        self::assertLessThan(4.0, $r['seconds']);
    }

    public function testSigtermFlushesAndTheProcessDiesByTheSignal(): void
    {
        if (!function_exists('pcntl_signal') || !function_exists('posix_kill')) {
            self::markTestSkipped('no pcntl and posix extensions');
        }
        $ingest = new Ingest();
        $r = $this->spawn('sigterm.php', $ingest, [], static function ($process, $stdout): void {
            fgets($stdout);
            proc_terminate($process, SIGTERM);
        });
        self::assertSame(SIGTERM, $r['signal']);
        self::assertStringNotContainsString('it should not get here', $r['out']);
        self::assertSame('before the signal', json_decode($ingest->requests('/v1/logs')[0]['body'], true)[0]['message']);
    }

    /**
     * Asks `php -S` for a page, which lives one request at a time, like PHP-FPM.
     *
     * @param array<string, string> $env
     * @return array{0: string, 1: string} the body and the status line
     */
    private function page(string $path, Ingest $ingest, array $env = []): array
    {
        $port = Ingest::freePort();
        $server = proc_open(
            [...Php::command(), '-d', 'display_errors=0', '-d', 'log_errors=0', '-S', '127.0.0.1:' . $port, '-t', __DIR__ . '/fixtures'],
            [0 => ['file', '/dev/null', 'r'], 1 => ['file', '/dev/null', 'w'], 2 => ['file', '/dev/null', 'w']],
            $pipes,
            null,
            $env + ['FITA_KEY' => self::KEY, 'FITA_HOST' => $ingest->url, 'FITA_TEST_CACHE' => $this->cache, 'PATH' => (string) getenv('PATH')],
        );
        self::assertIsResource($server);
        try {
            for ($i = 0; $i < 100 && @fsockopen('127.0.0.1', $port) === false; $i++) {
                usleep(50000);
            }
            $body = file_get_contents('http://127.0.0.1:' . $port . $path, false, stream_context_create(['http' => ['ignore_errors' => true, 'timeout' => 10]]));

            return [(string) $body, $http_response_header[0] ?? ''];
        } finally {
            proc_terminate($server);
            proc_close($server);
        }
    }

    public function testAPageServedByTheWebSapiSendsAtTheEndOfTheRequest(): void
    {
        $ingest = new Ingest();
        [$body, $status] = $this->page('/web.php?token=must-not-leak', $ingest);
        self::assertSame('response', $body);
        self::assertStringContainsString('502', $status);
        $logs = json_decode($ingest->requests('/v1/logs')[0]['body'] ?? '[]', true);
        self::assertSame(['on the page', 'page warning'], array_column($logs, 'message'));
        self::assertSame('u1', $logs[0]['user_id']);
        self::assertSame(['warn', 'php'], [$logs[1]['level'], $logs[1]['logger']]);
        // and the flag rules were fetched at the end, for the next requests
        self::assertCount(1, $ingest->requests('/v1/flags/rules'));
        self::assertNotEmpty(glob($this->cache . '/rules-*.json'));
    }

    public function testTheResponseIsDeliveredAfterTheAppEndsAndBeforeAnythingIsSent(): void
    {
        $order = (string) tempnam(sys_get_temp_dir(), 'fita-order');
        try {
            foreach (['/fpm.php' => ['end of the app', 'response delivered, with 0 requests'], '/fpm.php?no' => ['end of the app']] as $path => $expected) {
                file_put_contents($order, '');
                $ingest = new Ingest();
                [$body] = $this->page($path, $ingest, ['FITA_TEST_ORDER' => $order, 'FITA_TEST_REQUESTS' => $ingest->log]);
                self::assertSame('response', $body);
                self::assertSame($expected, file($order, FILE_IGNORE_NEW_LINES));
                self::assertCount(1, $ingest->requests('/v1/logs'));
            }
        } finally {
            unlink($order);
        }
    }
}
