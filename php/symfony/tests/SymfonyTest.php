<?php

declare(strict_types=1);

namespace FitaSh\Symfony\Tests;

use FitaSh\Tests\Support\Ingest;
use FitaSh\Tests\Support\Php;
use FitaSh\Tests\Support\Points;
use PHPUnit\Framework\TestCase;

/**
 * The FitaBundle in a real Symfony app (this directory), served by `php -S`, against the fake ingest: the app only has
 * the bundle registered and FITA_KEY in the environment.
 */
final class SymfonyTest extends TestCase
{
    private const KEY = 'fita_br_sec_test1234567890';

    private Ingest $ingest;
    private string $app;
    private string $cache;

    /** @var resource|null */
    private $server = null;
    private int $port = 0;

    protected function setUp(): void
    {
        $this->app = dirname(__DIR__);
        // the container cache is built again, as after a deploy
        self::remove($this->app . '/var');
        $this->cache = sys_get_temp_dir() . '/fita-test-symfony-' . bin2hex(random_bytes(6));
        $this->ingest = new Ingest();
    }

    protected function tearDown(): void
    {
        if ($this->server !== null) {
            proc_terminate($this->server);
            proc_close($this->server);
        }
        self::remove($this->cache);
    }

    private static function remove(string $path): void
    {
        if (is_file($path) || is_link($path)) {
            unlink($path);

            return;
        }
        foreach ([...(glob($path . '/[!.]*', GLOB_MARK) ?: []), ...(glob($path . '/.[!.]*', GLOB_MARK) ?: [])] as $f) {
            self::remove(rtrim($f, '/'));
        }
        @rmdir($path);
    }

    /** @return array<string, string> */
    private function env(bool $withKey = true): array
    {
        $env = [
            'APP_ENV' => 'prod',
            'APP_DEBUG' => '0',
            'FITA_HOST' => $this->ingest->url,
            'TEST_FITA_CACHE' => $this->cache,
            'PATH' => (string) getenv('PATH'),
        ];
        if ($withKey) {
            $env['FITA_KEY'] = self::KEY;
        }

        return $env;
    }

    /**
     * @param array<string, string> $headers
     * @return array{status: int, body: string}
     */
    private function get(string $path, array $headers = [], bool $withKey = true): array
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
        $lines = [];
        foreach ($headers as $k => $v) {
            $lines[] = $k . ': ' . $v;
        }
        $context = stream_context_create(['http' => ['ignore_errors' => true, 'timeout' => 30, 'header' => implode("\r\n", $lines)]]);
        $body = (string) @file_get_contents('http://127.0.0.1:' . $this->port . $path, false, $context);
        $status = 0;
        foreach ($http_response_header ?? [] as $line) {
            if (preg_match('#^HTTP/\S+\s+(\d{3})#', $line, $m) === 1) {
                $status = (int) $m[1];
            }
        }
        // data is sent on kernel.terminate, after the response: wait for it to arrive
        usleep(300000);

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
        foreach (['/orders/88231', '/orders/88232?token=x', '/crash', '/not-found', '/nothing/88233'] as $path) {
            $this->get($path);
        }
        self::assertSame([], $this->ingest->requests('/v1/metrics'), 'nothing is sent per request');
        $bodies = $this->metrics();
        self::assertSame(['GET - 404' => 1, 'GET /crash 500' => 1, 'GET /not-found 404' => 1, 'GET /orders/{id} 201' => 2], Points::requests($bodies));
        self::assertEquals(2, Points::of($bodies, 'orders.viewed')[0]['asDouble']);
        self::assertStringNotContainsString('8823', Points::labels($bodies));
    }

    /** @return list<array<string, mixed>> */
    private function errors(): array
    {
        return array_map(static fn (array $r): array => json_decode(explode("\n", $r['body'])[2], true), $this->ingest->requests('/api/1/envelope/'));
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

    public function testMonologGoesToFitaWithoutTheSecretInTheMessageAndStillToTheFile(): void
    {
        $r = $this->get('/log');
        self::assertSame([200, 'ok'], [$r['status'], $r['body']]);
        $log = array_values(array_filter($this->logs(), static fn ($l) => str_starts_with($l['message'], 'through Symfony Monolog')))[0] ?? null;
        self::assertNotNull($log, 'the Monolog log reached Fita');
        self::assertSame(['info', 7, '[redacted]', 'app', 'production'], [$log['level'], $log['order'], $log['password'], $log['logger'], $log['env']]);
        self::assertStringNotContainsString('must-not-leak', (string) json_encode($this->ingest->requests()));
        self::assertStringContainsString('through Symfony Monolog', (string) file_get_contents($this->app . '/var/log/app.log'), 'and is still in the file');
    }

    public function testUncaughtErrorGoesOnceAndTheRequestIsATrace(): void
    {
        self::assertSame(500, $this->get('/crash')['status']);
        $errors = $this->errors();
        self::assertCount(1, $errors);
        $value = end($errors[0]['exception']['values']);
        self::assertSame(['broke on Symfony', ['type' => 'symfony', 'handled' => false]], [$value['value'], $value['mechanism']]);
        // with fita-sh/fita-tracing installed, the request becomes the root span, with the code and the error
        $root = array_values(array_filter($this->spans(), static fn ($s) => $s['kind'] === 2))[0] ?? null;
        self::assertNotNull($root, 'the request span arrived');
        self::assertSame(['GET /crash', '/crash', '500', 2], [$root['name'], $root['attrs']['http.route'], $root['attrs']['http.response.status_code'], $root['status']['code']]);
        self::assertSame($root['traceId'], $errors[0]['contexts']['trace']['trace_id']);
    }

    public function testTheErrorAndTheEventCarryTheTemplateOfTheRouteAndNeverTheAddress(): void
    {
        self::assertSame(500, $this->get('/refunds/88231?token=must-not-leak')['status']);
        self::assertSame(['method' => 'GET', 'url' => '/refunds/{id}'], $this->errors()[0]['request']);
        self::assertContains('about to break', array_column($this->errors()[0]['breadcrumbs']['values'], 'message'));
        $event = json_decode($this->ingest->requests('/v1/events')[0]['body'], true)[0];
        self::assertSame(['refund.asked', '/refunds/{id}'], [$event['name'], $event['path']]);
        self::assertStringNotContainsString('88231', (string) json_encode([$this->errors(), $event]));
    }

    public function testTheHealthProbeIsNotATraceAndItsLogStillGoes(): void
    {
        self::assertSame(503, $this->get('/healthz')['status']);
        self::assertSame([], $this->spans());
        self::assertArrayHasKey('trace_id', array_values(array_filter($this->logs(), static fn ($l) => $l['message'] === 'health probed'))[0] ?? []);
    }

    public function testErrorTheAppSentAndRethrewGoesOnce(): void
    {
        self::assertSame(500, $this->get('/handled')['status']);
        $errors = $this->errors();
        self::assertCount(1, $errors);
        self::assertSame(['type' => 'generic', 'handled' => true], end($errors[0]['exception']['values'])['mechanism']);
    }

    public function testNotFoundIsAnAnswerAndNotAnError(): void
    {
        self::assertSame(404, $this->get('/not-found')['status']);
        self::assertSame(404, $this->get('/does-not-exist')['status']);
        self::assertSame([], $this->errors());
    }

    public function testAuthenticatedPersonGoesWithTheIdAndNeverTheEmail(): void
    {
        self::assertSame('ok', $this->get('/user', ['X-Test-User' => 'ana@example.com'])['body']);
        $log = array_values(array_filter($this->logs(), static fn ($l) => $l['message'] === 'with the user'))[0] ?? null;
        self::assertSame('42', $log['user_id'] ?? null);
        self::assertStringNotContainsString('ana@example.com', (string) json_encode($this->ingest->requests()));
        // the next request, with no login, does not carry the previous one's user
        $this->get('/log');
        $log = array_values(array_filter($this->logs(), static fn ($l) => str_starts_with($l['message'], 'through Symfony')))[0] ?? null;
        self::assertArrayNotHasKey('user_id', $log);
    }

    public function testPhpWarningIsALogOnceThroughSymfony(): void
    {
        self::assertSame('ok', $this->get('/warning')['body']);
        $warnings = array_values(array_filter($this->logs(), static fn ($l) => str_contains($l['message'], 'PHP warning')));
        self::assertCount(1, $warnings, (string) json_encode($warnings));
        // through Symfony's ErrorHandler, on the php channel, with the level Symfony gives it; the SDK does not
        // capture it a second time
        self::assertSame('php', $warnings[0]['logger'], (string) json_encode($warnings));
    }

    public function testWithoutKeyTheAppWorksAndNothingIsSent(): void
    {
        self::assertSame('ok', $this->get('/log', [], false)['body']);
        self::assertSame(500, $this->get('/crash', [], false)['status']);
        self::assertSame([], $this->ingest->requests());
    }

    public function testConsoleErrorGoesOnceAndTheExitCodeIsKept(): void
    {
        $process = proc_open(
            [...Php::command(), '-d', 'display_errors=0', $this->app . '/bin/console', 'fita:crash'],
            [0 => ['file', '/dev/null', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']],
            $pipes,
            $this->app,
            $this->env(),
        );
        stream_get_contents($pipes[1]);
        stream_get_contents($pipes[2]);
        self::assertSame(1, proc_close($process), 'the exit code is the one from Symfony');
        $errors = $this->errors();
        self::assertCount(1, $errors);
        self::assertSame(['broke in the command', 'symfony_console'], [end($errors[0]['exception']['values'])['value'], end($errors[0]['exception']['values'])['mechanism']['type']]);
    }
}
