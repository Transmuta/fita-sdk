<?php

declare(strict_types=1);

namespace FitaSh\Tests;

use FitaSh\Internal\Http;
use FitaSh\Tests\Support\Ingest;
use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;

/** The SDK's real HTTP, through streams and through curl. */
final class TransportTest extends TestCase
{
    /** @return iterable<string, array{string}> */
    public static function ways(): iterable
    {
        yield 'streams' => ['stream'];
        if (function_exists('curl_init')) {
            yield 'curl' => ['curl'];
        }
    }

    #[DataProvider('ways')]
    public function testPostWithHeadersAndStatus(string $via): void
    {
        $ingest = new Ingest(['/v1/logs' => [['status' => 429, 'headers' => ['retry-after' => '7']]]]);
        $http = new Http($via);
        $r = $http->request('POST', $ingest->url . '/v1/logs', ['authorization' => 'Bearer k', 'content-type' => 'application/json'], '[{"a":1}]', 5);
        self::assertSame(429, $r['status']);
        self::assertSame('7', $r['headers']['retry-after']);
        $r = $http->request('POST', $ingest->url . '/v1/logs', ['authorization' => 'Bearer k'], '[]', 5);
        self::assertSame(202, $r['status']);
        $got = $ingest->requests('/v1/logs')[0];
        self::assertSame('Bearer k', $got['headers']['authorization']);
        self::assertSame('[{"a":1}]', $got['body']);
    }

    public function testManyRequestsGoTogetherByCurlWithTheSameRules(): void
    {
        if (!function_exists('curl_multi_init')) {
            self::markTestSkipped('no curl extension');
        }
        $ingest = new Ingest([
            '/v1/logs' => [['sleep' => 0.6, 'status' => 202]],
            '/v1/events' => [['sleep' => 0.6, 'status' => 307, 'headers' => ['location' => '/v1/other']]],
            '/v1/traces' => [['sleep' => 0.6, 'status' => 429, 'headers' => ['retry-after' => '7']]],
        ]);
        // the slow one on an ingest of its own: a `php -S` process serves one request at a time
        $slow = new Ingest(['/v1/slow' => [['sleep' => 4, 'status' => 202]]]);
        $http = new Http();
        self::assertTrue($http->parallel());
        $post = static fn (string $url, string $body): array => ['method' => 'POST', 'url' => $url, 'headers' => ['authorization' => 'Bearer k', 'content-type' => 'application/json'], 'body' => $body];
        $start = microtime(true);
        $r = $http->requestMany([
            'logs' => $post($ingest->url . '/v1/logs', '[{"a":1}]'),
            'events' => $post($ingest->url . '/v1/events', '[]'),
            'traces' => $post($ingest->url . '/v1/traces', '[]'),
            'slow' => $post($slow->url . '/v1/slow', '[]'),
            'down' => $post('http://127.0.0.1:' . Ingest::freePort() . '/v1/logs', '[]'),
        ], 2.0, 65536);
        $seconds = microtime(true) - $start;
        // in parallel: one by one they would take 1.8 s plus the slow one; in parallel, the 2 s timeout
        self::assertLessThan(2.6, $seconds);
        self::assertSame(202, $r['logs']['status']);
        self::assertSame(307, $r['events']['status'], 'the redirect is not followed');
        self::assertSame([429, '7'], [$r['traces']['status'], $r['traces']['headers']['retry-after']]);
        self::assertSame(0, $r['slow']['status'], 'timed out');
        self::assertSame(0, $r['down']['status'], 'nobody is listening');
        self::assertCount(0, $ingest->requests('/v1/other'));
        $got = $ingest->requests('/v1/logs')[0];
        self::assertSame('Bearer k', $got['headers']['authorization']);
        self::assertSame('[{"a":1}]', $got['body']);
    }

    public function testWithTheStreamsForcedThereIsNoParallel(): void
    {
        self::assertFalse((new Http('stream'))->parallel());
    }

    #[DataProvider('ways')]
    public function testRedirectIsNotFollowed(string $via): void
    {
        $ingest = new Ingest(['/v1/logs' => [['status' => 307, 'headers' => ['location' => '/v1/other']]]]);
        $r = (new Http($via))->request('POST', $ingest->url . '/v1/logs', ['authorization' => 'Bearer k'], '[]', 5);
        self::assertSame(307, $r['status']);
        self::assertCount(1, $ingest->requests());
    }

    #[DataProvider('ways')]
    public function testNetworkFailureIsStatusZero(string $via): void
    {
        $r = (new Http($via))->request('POST', 'http://127.0.0.1:' . Ingest::freePort() . '/v1/logs', [], '[]', 1);
        self::assertSame(0, $r['status']);
    }

    #[DataProvider('ways')]
    public function testCertificateNobodySignedIsRefused(string $via): void
    {
        if (!extension_loaded('openssl')) {
            self::markTestSkipped('no openssl');
        }
        $dir = sys_get_temp_dir() . '/fita-tls-' . bin2hex(random_bytes(4));
        mkdir($dir, 0700);
        $key = openssl_pkey_new(['private_key_bits' => 2048, 'private_key_type' => OPENSSL_KEYTYPE_RSA]);
        $csr = openssl_csr_new(['commonName' => '127.0.0.1'], $key);
        $cert = openssl_csr_sign($csr, null, $key, 1);
        openssl_x509_export($cert, $pem);
        openssl_pkey_export($key, $pemKey);
        file_put_contents($dir . '/cert.pem', $pem . $pemKey);
        $port = Ingest::freePort();
        $server = proc_open([PHP_BINARY, __DIR__ . '/fixtures/tls_server.php', (string) $port, $dir . '/cert.pem'], [1 => ['pipe', 'w'], 2 => ['file', '/dev/null', 'w']], $pipes);
        try {
            fgets($pipes[1]);
            $r = (new Http($via))->request('POST', 'https://127.0.0.1:' . $port . '/v1/logs', [], '[]', 3);
            self::assertSame(0, $r['status'], 'a certificate without a trusted signature is refused');
        } finally {
            proc_terminate($server);
            proc_close($server);
            unlink($dir . '/cert.pem');
            rmdir($dir);
        }
    }

    #[DataProvider('ways')]
    public function testALongAnswerIsReadUpToTheCeiling(string $via): void
    {
        $ingest = new Ingest(['/v1/logs' => [['status' => 200, 'body' => str_repeat('x', 300000)], ['status' => 200, 'body' => str_repeat('y', 300)]]]);
        $http = new Http($via);
        $r = $http->request('POST', $ingest->url . '/v1/logs', [], '[]', 5, 100000);
        self::assertSame([200, str_repeat('x', 100000)], [$r['status'], $r['body']]);
        self::assertSame(str_repeat('y', 300), $http->request('POST', $ingest->url . '/v1/logs', [], '[]', 5, 100000)['body']);
    }

    /** A server that answers in drips does not go past the request's timeout, even though each piece arrives in time. */
    #[DataProvider('ways')]
    public function testAnAnswerThatDripsStopsAtTheDeadline(string $via): void
    {
        $server = stream_socket_server('tcp://127.0.0.1:0');
        self::assertIsResource($server);
        $process = proc_open(
            [PHP_BINARY, '-n', '-r', '$s = fopen("php://fd/3", "r+"); $c = stream_socket_accept($s, 10); fread($c, 9999); fwrite($c, "HTTP/1.1 200 OK\r\n\r\n"); for ($i = 0; $i < 60; $i++) { @fwrite($c, "x"); usleep(100000); }'],
            [1 => ['file', '/dev/null', 'w'], 2 => ['file', '/dev/null', 'w'], 3 => $server],
            $pipes,
        );
        self::assertIsResource($process);
        try {
            $start = microtime(true);
            (new Http($via))->request('GET', 'http://' . stream_socket_get_name($server, false) . '/v1/flags/rules', [], null, 0.6);
            self::assertLessThan(2.0, microtime(true) - $start);
        } finally {
            proc_terminate($process);
            proc_close($process);
        }
    }

    public function testOnlyLocalHttpWithoutOpensslNorCurlIsReachable(): void
    {
        $http = new Http();
        self::assertTrue($http->canReach('http://127.0.0.1:9'));
        self::assertSame(extension_loaded('openssl') || function_exists('curl_init'), $http->canReach('https://in-br.fita.sh'));
    }
}
