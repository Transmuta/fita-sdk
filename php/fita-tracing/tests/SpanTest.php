<?php

declare(strict_types=1);

namespace FitaSh\Tracing\Tests;

use FitaSh\Client;
use FitaSh\Tests\Support\Contract;
use FitaSh\Tests\Support\FakeHttp;
use FitaSh\Tracing\Tracing;
use GuzzleHttp\Promise\Promise;
use GuzzleHttp\Promise\Utils;
use OpenTelemetry\API\Globals;
use OpenTelemetry\API\Trace\Span;
use PHPUnit\Framework\TestCase;

/** `Fita::span`, and the requests that do not become a trace. */
final class SpanTest extends TestCase
{
    use Contract;

    private const KEY = 'fita_br_sec_test1234567890';

    private FakeHttp $http;
    private Client $client;

    protected function setUp(): void
    {
        $this->start([]);
    }

    protected function tearDown(): void
    {
        Tracing::shutdown();
        $this->client->close(0.1);
    }

    /** @param array<string, mixed> $options */
    private function start(array $options): void
    {
        Tracing::shutdown();
        $this->http = new FakeHttp();
        $this->client = new Client(['http' => $this->http, 'mode' => 'cli', 'writer' => static fn () => null]);
        $this->client->init($options + ['key' => self::KEY, 'host' => 'http://127.0.0.1:9', 'cache_dir' => false, 'flush_on_exit' => false, 'php_errors' => false, 'capture_uncaught' => false]);
        Tracing::start();
    }

    /** @return array<string, array<string, mixed>> the spans that were sent, by name */
    private function spans(): array
    {
        $this->client->flush();
        $out = [];
        foreach ($this->http->to('/v1/traces') as $r) {
            foreach (json_decode((string) $r['body'], true)['resourceSpans'] as $rs) {
                foreach ($rs['scopeSpans'] as $ss) {
                    $out += array_column($ss['spans'], null, 'name');
                }
            }
        }

        return $out;
    }

    public function testADriversTextIsHiddenInEveryTextOfASpan(): void
    {
        foreach (['to postgres://shop:password@db.example/shop', "Duplicate entry 'ana@example.com' for key 'users.email'"] as $text) {
            try {
                $this->client->span($text, static fn () => throw new \RuntimeException($text), ['why' => $text]);
                self::fail('it breaks');
            } catch (\RuntimeException) {
            }
        }
        $names = array_keys($this->spans());
        self::assertSame(['to postgres://shop:[redacted]@db.example/shop', "Duplicate entry '[redacted]' for key 'users.email'"], $names);
        $sent = implode("\n", array_column($this->http->to('/v1/traces'), 'body'));
        self::assertStringNotContainsString('shop:password', $sent);
        self::assertStringNotContainsString('ana@example.com', $sent);
        // the name, the attribute, the status, and the event's message and stack
        self::assertSame(5, substr_count($sent, 'shop:[redacted]@db.example'));
    }

    /** The query of a span, whatever instrumentation made it, as it reaches Fita. */
    public function testTheValuesOfAQueryDoNotLeaveInASpan(): void
    {
        $contract = self::load('driver_text.json');
        $tracer = Globals::tracerProvider()->getTracer('other');
        foreach ($contract['queries'] as $i => $case) {
            $tracer->spanBuilder("query $i")->startSpan()
                ->setAttributes(['db.system' => $case['system'] ?? '', 'db.query.text' => $case['input'], 'db.statement' => $case['input']]
                    + (isset($case['operation']) ? ['db.operation.name' => $case['operation']] : []))->end();
        }
        foreach ($contract['query_names'] as $case) {
            $tracer->spanBuilder($case['span'])->startSpan()->setAttributes(['db.system' => $case['system'] ?? '', 'db.statement' => $case['query']])->end();
        }
        $tracer->spanBuilder("it's")->startSpan()->end();
        $spans = $this->spans();
        self::assertArrayHasKey("it's", $spans, 'with no query, the name stays');
        foreach ($contract['queries'] as $i => $case) {
            $attributes = array_column($spans["query $i"]['attributes'], 'value', 'key');
            foreach (['db.query.text', 'db.statement'] as $key) {
                self::assertSame($case['expected'], $attributes[$key]['stringValue'], $case['name']);
            }
        }
        foreach ($contract['query_names'] as $case) {
            self::assertArrayHasKey($case['expected'], $spans, $case['name']);
        }
    }

    public function testASpanAroundTheWorkWithItsAttributesAndItsParent(): void
    {
        $c = $this->client;
        self::assertSame(7, $c->span('outer', static fn (): int => $c->span('inner', static function () use ($c): int {
            $c->info('inside');

            return 7;
        }, ['items' => 3, 'password' => 'x'])));
        self::assertFalse(Span::getCurrent()->getContext()->isValid(), 'closed');
        $spans = $this->spans();
        self::assertSame($spans['outer']['spanId'], $spans['inner']['parentSpanId']);
        self::assertSame([['key' => 'items', 'value' => ['intValue' => '3']], ['key' => 'password', 'value' => ['stringValue' => '[redacted]']]], $spans['inner']['attributes']);
        self::assertSame($spans['inner']['spanId'], $this->http->items('/v1/logs')[0]['span_id']);
    }

    public function testAnErrorMarksTheSpanAndReachesTheAppWithoutTheRowsValues(): void
    {
        $error = new \PDOException("SQLSTATE[23000]: Integrity constraint violation: 1062 Duplicate entry 'ana@example.com' for key 'users.email'");
        try {
            $this->client->span('save', static fn () => throw $error);
            self::fail('the error belongs to the app');
        } catch (\PDOException $caught) {
            self::assertSame($error, $caught);
        }
        $span = $this->spans()['save'];
        self::assertSame(2, $span['status']['code']);
        self::assertStringContainsString("for key 'users.email'", $span['status']['message']);
        self::assertStringNotContainsString('ana@example.com', (string) json_encode($span));
    }

    public function testAPromiseIsFollowedUntilItSettles(): void
    {
        $done = new Promise();
        $lost = new Promise();
        self::assertSame($done, $this->client->span('done', static fn () => $done));
        $this->client->span('lost', static fn () => $lost);
        self::assertSame([], $this->spans());
        $done->resolve('ok');
        $lost->reject(new \RuntimeException('late'));
        Utils::queue()->run();
        $spans = $this->spans();
        self::assertSame([0, 2], [$spans['done']['status']['code'], $spans['lost']['status']['code']]);
    }

    /** @param array<string, string> $extra */
    private static function get(string $path, array $extra = []): array
    {
        return $extra + ['REQUEST_METHOD' => 'GET', 'REQUEST_URI' => $path];
    }

    public function testTheRoutineIsLeftOutWithEverythingItStartedAndItsLogsKeepTheTrace(): void
    {
        $trace = '00-' . str_repeat('a', 32) . '-' . str_repeat('b', 16) . '-01';
        $tracer = Globals::tracerProvider()->getTracer('app');
        try {
            Tracing::request(self::get('/healthz', ['HTTP_TRACEPARENT' => $trace]), function () use ($tracer): never {
                $child = $tracer->spanBuilder('ping')->startSpan();
                $scope = $child->activate();
                $child->end();
                // it starts after its parent ended
                $tracer->spanBuilder('deeper')->startSpan()->end();
                $scope->detach();
                $this->client->error('health probed');
                throw new \LogicException('the probe fails');
            });
        } catch (\LogicException) {
        }
        self::assertSame([], $this->spans());
        self::assertSame(str_repeat('a', 32), $this->http->items('/v1/logs')[0]['trace_id']);
    }

    public function testTheSameTraceIdFromOutsideIsTracedAsUsual(): void
    {
        $trace = '00-' . str_repeat('a', 32) . '-' . str_repeat('b', 16) . '-01';
        Tracing::request(self::get('/healthz', ['HTTP_TRACEPARENT' => $trace]), static fn (): int => 1);
        Tracing::request(self::get('/app.css'), static fn (): int => 1);
        Tracing::request(['REQUEST_METHOD' => 'PUT', 'HTTP_TRACEPARENT' => $trace] + self::get('/orders'), static fn (): int => 1);
        self::assertSame(['PUT'], array_keys($this->spans()));
    }

    public function testTheAppKeepsTheRoutine(): void
    {
        $this->start(['trace_routine' => true, 'ignore_static_assets' => false]);
        Tracing::request(self::get('/healthz'), static fn (): int => 1);
        Tracing::request(['REQUEST_METHOD' => 'HEAD'] + self::get('/app.css'), static fn (): int => 1);
        self::assertSame(['GET', 'HEAD'], array_keys($this->spans()));
        $this->start(['ignore_paths' => ['/internal']]);
        Tracing::request(self::get('/internal/ping'), static fn (): int => 1);
        self::assertSame([], $this->spans());
    }
}
