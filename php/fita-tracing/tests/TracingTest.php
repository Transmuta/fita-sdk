<?php

declare(strict_types=1);

namespace FitaSh\Tracing\Tests;

use FitaSh\Client;
use FitaSh\Internal\Bridge;
use FitaSh\Tests\Support\FakeHttp;
use FitaSh\Tests\Support\Ingest;
use FitaSh\Tests\Support\Php;
use FitaSh\Tracing\Guzzle;
use FitaSh\Tracing\Tracing;
use FitaSh\Tracing\Work;
use GuzzleHttp\Client as HttpClient;
use GuzzleHttp\HandlerStack;
use GuzzleHttp\Promise\Create;
use GuzzleHttp\Psr7\Response;
use OpenTelemetry\API\Globals;
use OpenTelemetry\API\Instrumentation\Configurator;
use OpenTelemetry\API\Trace\Span;
use OpenTelemetry\API\Trace\SpanKind;
use OpenTelemetry\API\Trace\StatusCode;
use OpenTelemetry\API\Trace\TracerInterface;
use OpenTelemetry\API\Trace\TracerProviderInterface;
use PHPUnit\Framework\TestCase;

final class TracingTest extends TestCase
{
    private const KEY = 'fita_br_sec_test1234567890';

    private FakeHttp $http;
    private Client $client;

    protected function setUp(): void
    {
        $this->http = new FakeHttp();
        $this->client = new Client(['http' => $this->http, 'mode' => 'cli', 'writer' => static fn () => null]);
        $this->client->init(['key' => self::KEY, 'host' => 'http://127.0.0.1:9', 'cache_dir' => false, 'flush_on_exit' => false, 'php_errors' => false, 'capture_uncaught' => false]);
        Tracing::start();
    }

    protected function tearDown(): void
    {
        Tracing::shutdown();
        $this->client->close(0.1);
    }

    /** @return list<array<string, mixed>> all the spans that were sent */
    private function spans(): array
    {
        $out = [];
        foreach ($this->http->to('/v1/traces') as $r) {
            foreach (json_decode((string) $r['body'], true)['resourceSpans'] as $rs) {
                foreach ($rs['scopeSpans'] as $ss) {
                    foreach ($ss['spans'] as $s) {
                        $s['attrs'] = array_column(array_map(static fn ($a) => ['k' => $a['key'], 'v' => array_values($a['value'])[0]], $s['attributes']), 'v', 'k');
                        $s['resource'] = array_column(array_map(static fn ($a) => ['k' => $a['key'], 'v' => array_values($a['value'])[0]], $rs['resource']['attributes']), 'v', 'k');
                        $out[] = $s;
                    }
                }
            }
        }

        return $out;
    }

    public function testTheNamesOfSpansAndEventsAndTheStatusFollowTheContract(): void
    {
        $cases = json_decode((string) file_get_contents(__DIR__ . '/../../../contract/traces.json'), true)['names'];
        self::assertGreaterThan(3, count($cases));
        $tracer = Globals::tracerProvider()->getTracer('names');
        foreach ($cases as $c) {
            $span = $tracer->spanBuilder($c['input'])->startSpan();
            $span->addEvent($c['input']);
            $span->setStatus(StatusCode::STATUS_ERROR, $c['input']);
            $span->end();
        }
        $this->client->flush();
        $got = array_map(static fn (array $s): array => [$s['name'], $s['events'][0]['name'], $s['status']['message']], $this->spans());
        self::assertEqualsCanonicalizing(array_map(static fn (array $c): array => array_fill(0, 3, $c['expected']), $cases), $got);
    }

    public function testTheRequestBecomesATraceWithPersonVariantErrorAndLogs(): void
    {
        $c = $this->client;
        $c->ready(5);
        $server = [
            'REQUEST_METHOD' => 'POST',
            'REQUEST_URI' => '/v1/checkout?token=must-not-leak&page=2',
            'HTTP_HOST' => 'shop.example:8080',
            'HTTP_TRACEPARENT' => '00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01',
            'SERVER_PROTOCOL' => 'HTTP/1.1',
        ];
        $result = Tracing::request($server, static function () use ($c) {
            return $c->withUser('u_4932', static function () use ($c) {
                $c->flag('new-checkout', false);
                $inner = Globals::tracerProvider()->getTracer('app')->spanBuilder('db')->startSpan();
                $scope = $inner->activate();
                $c->info('charging order');
                $c->captureError(new \RuntimeException('gateway down'));
                $scope->detach();
                $inner->end();

                return new class () {
                    public function getStatusCode(): int
                    {
                        return 502;
                    }
                };
            });
        });
        self::assertSame(502, $result->getStatusCode());
        $c->flush();
        $spans = $this->spans();
        $byName = array_column($spans, null, 'name');
        $root = $byName['POST'];
        self::assertSame('0af7651916cd43dd8448eb211c80319c', $root['traceId'], 'continues the trace of the caller');
        self::assertSame('b7ad6b7169203331', $root['parentSpanId']);
        self::assertSame(2, $root['kind']);
        self::assertSame('u_4932', $root['attrs']['enduser.id']);
        self::assertSame('on', $root['attrs']['flag.new-checkout'], 'the variant goes on the root span too');
        self::assertSame('502', $root['attrs']['http.response.status_code']);
        self::assertSame(2, $root['status']['code']);
        self::assertSame('token=[redacted]&page=2', $root['attrs']['url.query']);
        self::assertSame(['shop.example', '8080'], [$root['attrs']['server.address'], $root['attrs']['server.port']]);
        $inner = $byName['db'];
        self::assertSame($root['spanId'], $inner['parentSpanId']);
        self::assertSame('exception', $inner['events'][0]['name']);
        self::assertSame(2, $inner['status']['code']);
        // without service, the name of the app's package (the root composer.json, here the one from this package)
        self::assertSame(['fita-tracing', 'php'], [$root['resource']['service.name'], $root['resource']['telemetry.sdk.language']]);
        $log = $this->http->items('/v1/logs')[0];
        self::assertSame([$inner['traceId'], $inner['spanId']], [$log['trace_id'], $log['span_id']]);
        $event = json_decode(explode("\n", (string) $this->http->to('/api/1/envelope/')[0]['body'])[2], true);
        self::assertSame($inner['traceId'], $event['contexts']['trace']['trace_id']);
        self::assertStringNotContainsString('must-not-leak', json_encode($this->http->requests));
    }

    public function testTheSdksOwnSendingIsNotTraced(): void
    {
        $seen = 0;
        $this->http->onRequest = function () use (&$seen): void {
            // an automatic instrumentation would create a span here, inside the send
            $span = Globals::tracerProvider()->getTracer('auto-curl')->spanBuilder('sdk send')->startSpan();
            $span->end();
            $seen++;
        };
        $this->client->info('a log');
        $this->client->flush();
        $this->client->flush();
        self::assertGreaterThan(0, $seen);
        self::assertSame([], array_filter($this->spans(), static fn ($s) => $s['name'] === 'sdk send'));
    }

    public function testSpansBeforeInitWaitForIt(): void
    {
        Tracing::shutdown();
        $this->client->close(0.1);
        $http = new FakeHttp();
        $client = new Client(['http' => $http, 'mode' => 'cli', 'writer' => static fn () => null]);
        Tracing::start();
        $span = Globals::tracerProvider()->getTracer('app')->spanBuilder('early')->startSpan();
        $span->end();
        $client->init(['key' => self::KEY, 'host' => 'http://127.0.0.1:9', 'cache_dir' => false, 'flush_on_exit' => false, 'php_errors' => false, 'capture_uncaught' => false]);
        $client->flush();
        self::assertStringContainsString('"name":"early"', (string) ($http->to('/v1/traces')[0]['body'] ?? ''));
        $client->close(0.1);
        $this->client = $client;
    }

    public function testADefectInTracingNeverReachesTheApp(): void
    {
        Bridge::$tracing = new class () implements \FitaSh\Internal\TracingBridge {
            public function current(): ?array
            {
                throw new \Error('fault');
            }

            public function onFlag(string $name, string $variant): void
            {
                throw new \Error('fault');
            }

            public function onUser(string $id): void
            {
                throw new \Error('fault');
            }

            public function onError(mixed $error): void
            {
                throw new \Error('fault');
            }

            public function span(string $name, callable $fn, array $attributes): mixed
            {
                return $fn();
            }

            public function suppress(callable $fn): mixed
            {
                throw new \Error('fault');
            }

            public function flush(bool $ending): void
            {
                throw new \Error('fault');
            }
        };
        $c = $this->client;
        $c->ready(5);
        $c->withUser('u1', static function () use ($c): void {
            self::assertTrue($c->flag('new-checkout', false));
            $c->info('carries on');
            $c->captureError(new \RuntimeException('x'));
        });
        self::assertTrue($c->flush());
        self::assertSame('carries on', $this->http->items('/v1/logs')[0]['message']);
        self::assertFalse(Span::getCurrent()->isRecording());
    }

    public function testABrokenOpenTelemetryOfTheAppDoesNotStopTheWork(): void
    {
        Tracing::shutdown();
        $broken = new class () implements TracerProviderInterface {
            public function getTracer(string $name, ?string $version = null, ?string $schemaUrl = null, iterable $attributes = []): TracerInterface
            {
                return new class () implements TracerInterface {
                    public function spanBuilder(string $spanName): never
                    {
                        throw new \Error('fault');
                    }

                    public function isEnabled(): bool
                    {
                        return true;
                    }
                };
            }
        };
        $scope = Configurator::create()->withTracerProvider($broken)->activate();
        try {
            Tracing::start();
            self::assertSame(1, Tracing::request(['REQUEST_METHOD' => 'GET'], static fn (): int => 1));
            self::assertSame(2, $this->client->span('ours', static fn (): int => 2));
            self::assertNull(Work::start('job', SpanKind::KIND_CONSUMER, []));
            Tracing::startRequest(['REQUEST_METHOD' => 'GET']);
            Tracing::status(200);
            Tracing::endRequest();
            $stack = new HandlerStack(static fn () => Create::promiseFor(new Response(204)));
            $stack->push(Guzzle::middleware(['*']));
            self::assertSame(204, (new HttpClient(['handler' => $stack]))->get('http://127.0.0.1/')->getStatusCode());
        } finally {
            $scope->detach();
        }
        self::assertSame([], $this->spans());
    }

    public function testAppWithItsOwnProviderAddsTheFitaProcessor(): void
    {
        $ingest = new Ingest();
        $env = 'FITA_KEY=' . self::KEY . ' FITA_HOST=' . $ingest->url;
        $out = shell_exec($env . ' ' . implode(' ', array_map('escapeshellarg', Php::command())) . ' ' . escapeshellarg(__DIR__ . '/fixtures/app_provider.php') . ' 2>&1');
        $got = json_decode(trim((string) $out), true);
        self::assertIsArray($got, (string) $out);
        self::assertTrue($got['same'], 'start does not create a second provider');
        self::assertSame(1, $got['app_exporter'], 'the exporter of the app keeps receiving');
        $traces = $ingest->requests('/v1/traces');
        self::assertNotEmpty($traces);
        self::assertSame(1, substr_count(implode('', array_column($traces, 'body')), '"spanId"'), 'each span goes once');
        self::assertStringContainsString($got['trace'], $traces[0]['body']);
        self::assertSame($got['trace'], json_decode($ingest->requests('/v1/logs')[0]['body'], true)[0]['trace_id']);
    }
}
