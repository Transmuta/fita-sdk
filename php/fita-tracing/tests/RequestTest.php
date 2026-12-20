<?php

declare(strict_types=1);

namespace FitaSh\Tracing\Tests;

use FitaSh\Client;
use FitaSh\Tests\Support\FakeHttp;
use FitaSh\Tracing\Targets;
use FitaSh\Tracing\Tracing;
use GuzzleHttp\Psr7\Response;
use OpenTelemetry\API\Trace\Span;
use OpenTelemetry\API\Trace\SpanKind;
use OpenTelemetry\Context\Context;
use PHPUnit\Framework\TestCase;

/** The request span: in a worker (`Tracing::request`) and through a framework integration. */
final class RequestTest extends TestCase
{
    private FakeHttp $http;
    private Client $client;

    protected function setUp(): void
    {
        $this->http = new FakeHttp();
        $this->client = new Client(['http' => $this->http, 'mode' => 'cli', 'writer' => static fn () => null]);
        $this->client->init(['key' => 'fita_br_sec_test1234567890', 'host' => 'http://127.0.0.1:9', 'cache_dir' => false, 'flush_on_exit' => false, 'php_errors' => false, 'capture_uncaught' => false]);
    }

    protected function tearDown(): void
    {
        Tracing::shutdown();
        $this->client->close(0.1);
    }

    /** @return list<array<string, mixed>> the spans that were sent, with the attributes as a map */
    private function spans(): array
    {
        $this->client->flush();
        $out = [];
        foreach ($this->http->to('/v1/traces') as $r) {
            foreach (json_decode((string) $r['body'], true)['resourceSpans'] as $rs) {
                foreach ($rs['scopeSpans'] as $ss) {
                    foreach ($ss['spans'] as $s) {
                        $s['attrs'] = array_map(static fn (array $v): mixed => array_values($v)[0], array_column($s['attributes'], 'value', 'key'));
                        $out[] = $s;
                    }
                }
            }
        }

        return $out;
    }

    public function testARequestOfAWorkerIsASpanWithWhatTheServerSaid(): void
    {
        Tracing::start();
        $trace = str_repeat('a', 31) . '1';
        $answer = Tracing::request([
            'REQUEST_METHOD' => 'POST', 'REQUEST_URI' => '/orders/7?token=must-not-leak&p=2', 'HTTPS' => 'on', 'HTTP_HOST' => 'shop.example:8443',
            'HTTP_TRACEPARENT' => '00-' . $trace . '-' . str_repeat('b', 16) . '-01', 'HTTP_USER_AGENT' => 'curl/8', 'REMOTE_ADDR' => '10.0.0.9',
            'SERVER_PROTOCOL' => 'HTTP/2.0',
        ], static function (): Response {
            self::assertTrue(Span::getCurrent()->isRecording());

            return new Response(201);
        });
        self::assertSame(201, $answer->getStatusCode());
        self::assertFalse(Span::getCurrent()->getContext()->isValid(), 'the span does not stay active for the next one');
        [$span] = $this->spans();
        self::assertSame([$trace, str_repeat('b', 16), 2], [$span['traceId'], $span['parentSpanId'], $span['kind']]);
        self::assertSame(0, $span['status']['code']);
        self::assertEquals([
            'http.request.method' => 'POST', 'url.path' => '/orders/7', 'url.scheme' => 'https', 'url.query' => 'token=[redacted]&p=2',
            'server.address' => 'shop.example', 'server.port' => 8443, 'client.address' => '10.0.0.9', 'user_agent.original' => 'curl/8',
            'network.protocol.version' => '2.0', 'http.response.status_code' => 201,
        ], $span['attrs']);
    }

    public function testTheErrorOfTheAppGoesOnAndMarksTheSpan(): void
    {
        Tracing::start();
        $error = new \RuntimeException('broke');
        try {
            Tracing::request(['HTTP_HOST' => '[::1]:80'], static fn () => throw $error);
            self::fail('the error belongs to the app, and reaches it');
        } catch (\RuntimeException $seen) {
            self::assertSame($error, $seen);
        }
        [$span] = $this->spans();
        self::assertSame([2, 'broke'], [$span['status']['code'], $span['status']['message']]);
        self::assertSame(['GET', '/', '::1'], [$span['attrs']['http.request.method'], $span['attrs']['url.path'], $span['attrs']['server.address']]);
    }

    public function testWithoutTheStartTheWorkRunsAsItWould(): void
    {
        self::assertSame(7, Tracing::request([], static fn (): int => 7));
        Tracing::startRequest([]);
        Tracing::status(500);
        Tracing::route('/x');
        Tracing::endRequest(500);
        Tracing::shutdown();
        self::assertNull(Tracing::state());
        self::assertSame([], $this->spans());
    }

    public function testTheIntegrationOpensNamesAndClosesTheRequest(): void
    {
        Tracing::start();
        $began = microtime(true) - 2;
        Tracing::startRequest(['REQUEST_METHOD' => 'GET', 'REQUEST_URI' => '/orders/7', 'SERVER_NAME' => 'shop', 'SERVER_PORT' => '80', 'REQUEST_TIME_FLOAT' => $began]);
        $trace = Span::getCurrent()->getContext()->getTraceId();
        Tracing::startRequest(['REQUEST_METHOD' => 'POST']);
        self::assertSame($trace, Span::getCurrent()->getContext()->getTraceId(), 'one is already open');
        Tracing::route('');
        Tracing::route('orders/{id}');
        Tracing::endRequest(503);
        self::assertFalse(Span::getCurrent()->getContext()->isValid());
        [$span] = $this->spans();
        self::assertSame(['GET /orders/{id}', '/orders/{id}', 2], [$span['name'], $span['attrs']['http.route'], $span['status']['code']]);
        self::assertEquals([503, 'shop', 80], [$span['attrs']['http.response.status_code'], $span['attrs']['server.address'], $span['attrs']['server.port']]);
        self::assertEqualsWithDelta($began, (int) $span['startTimeUnixNano'] / 1e9, 0.01, 'it starts when the request arrived');
    }

    public function testStartAgainDoesNothingAndTheReleaseGoesInTheResource(): void
    {
        $this->client->close();
        $this->client = new Client(['http' => $this->http, 'mode' => 'cli', 'writer' => static fn () => null]);
        Tracing::start(['trace_propagation_targets' => 'a.example']);
        Tracing::start(['trace_propagation_targets' => 'b.example']);
        self::assertSame(['a.example'], Tracing::state()['targets'] ?? null);
        // without init, the wait has a cap: the last 2,000 are kept
        $tracer = Tracing::state()['tracer'];
        for ($i = 0; $i < 2005; $i++) {
            $tracer->spanBuilder('n' . $i)->startSpan()->end();
        }
        $this->client->init(['key' => 'fita_br_sec_test1234567890', 'host' => 'http://127.0.0.1:9', 'release' => 'v7', 'cache_dir' => false, 'flush_on_exit' => false, 'php_errors' => false, 'capture_uncaught' => false]);
        $names = array_column($this->spans(), 'name');
        self::assertCount(2000, $names);
        self::assertSame('n5', $names[0]);
        self::assertStringContainsString('{"key":"service.version","value":{"stringValue":"v7"}}', (string) $this->http->to('/v1/traces')[0]['body']);
    }

    public function testEachTypeOfAttributeHasItsOwnInOtlp(): void
    {
        Tracing::start();
        $state = Tracing::state();
        self::assertNotNull($state);
        $state['tracer']->spanBuilder('work')->setSpanKind(SpanKind::KIND_PRODUCER)->setParent(Context::getRoot())
            ->setAttributes(['b' => true, 'i' => 7, 'f' => 0.5, 'l' => ['a', 'b']])
            ->startSpan()->addEvent('milestone', ['n' => 1])->end();
        [$span] = $this->spans();
        self::assertSame(4, $span['kind']);
        self::assertEquals(
            ['b' => ['boolValue' => true], 'i' => ['intValue' => '7'], 'f' => ['doubleValue' => 0.5], 'l' => ['arrayValue' => ['values' => [['stringValue' => 'a'], ['stringValue' => 'b']]]]],
            array_column($span['attributes'], 'value', 'key'),
        );
        self::assertSame(['milestone', [['key' => 'n', 'value' => ['intValue' => '1']]]], [$span['events'][0]['name'], $span['events'][0]['attributes']]);
    }

    public function testATargetWithTheWrongShapeIsIgnoredAndAListInATextIsRead(): void
    {
        $log = ini_set('error_log', '/dev/null');
        try {
            self::assertSame(['a.example', '*.b.example'], Targets::parse(' A.example , *.b.example,'));
            self::assertSame([['regex' => '#x#']], Targets::parse([['regex' => '#x#'], ['regex' => '#('], 7, '']));
            self::assertSame([], Targets::parse(7));
            self::assertFalse(Targets::match(['a.example'], '/no-host'));
        } finally {
            ini_set('error_log', (string) $log);
        }
    }
}
