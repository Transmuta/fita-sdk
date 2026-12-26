<?php

declare(strict_types=1);

namespace FitaSh\Tracing\Tests;

use FitaSh\Client;
use FitaSh\Tests\Support\Contract;
use FitaSh\Tests\Support\FakeHttp;
use FitaSh\Tracing\Guzzle;
use FitaSh\Tracing\Targets;
use FitaSh\Tracing\Tracing;
use GuzzleHttp\Exception\ConnectException;
use GuzzleHttp\Exception\ServerException;
use GuzzleHttp\Handler\MockHandler;
use GuzzleHttp\HandlerStack;
use GuzzleHttp\Promise\Create;
use GuzzleHttp\Promise\PromiseInterface;
use GuzzleHttp\Psr7\Request;
use GuzzleHttp\Psr7\Response;
use OpenTelemetry\API\Globals;
use OpenTelemetry\API\Trace\SpanKind;
use PHPUnit\Framework\TestCase;
use Psr\Http\Message\RequestInterface;

/** The Guzzle middleware, against the real Guzzle (the one from require-dev), with MockHandler. */
final class GuzzleTest extends TestCase
{
    use Contract;

    private const KEY = 'fita_br_sec_test1234567890';

    private FakeHttp $http;
    private Client $client;

    /** @var list<RequestInterface> */
    private array $seen = [];

    protected function setUp(): void
    {
        $this->http = new FakeHttp();
        $this->start([]);
    }

    /** @param array<string, mixed> $options */
    private function start(array $options): void
    {
        $this->client = new Client(['http' => $this->http, 'mode' => 'cli', 'writer' => static fn () => null]);
        $this->client->init($options + ['key' => self::KEY, 'host' => 'http://127.0.0.1:9', 'cache_dir' => false, 'flush_on_exit' => false, 'php_errors' => false, 'capture_uncaught' => false]);
    }

    protected function tearDown(): void
    {
        Tracing::shutdown();
        $this->client->close(0.1);
    }

    /** @param list<mixed> $answers */
    private function guzzle(array $answers, ?array $targets = null): \GuzzleHttp\Client
    {
        $mock = new MockHandler($answers);
        $stack = HandlerStack::create($mock);
        $stack->push(Guzzle::middleware($targets));
        $stack->push(function (callable $next) {
            return function (RequestInterface $request, array $options) use ($next) {
                $this->seen[] = $request;

                return $next($request, $options);
            };
        }, 'spy');

        return new \GuzzleHttp\Client(['handler' => $stack]);
    }

    /** @return list<array<string, mixed>> */
    private function spans(): array
    {
        $this->client->flush();
        $out = [];
        foreach ($this->http->to('/v1/traces') as $r) {
            foreach (json_decode((string) $r['body'], true)['resourceSpans'] as $rs) {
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

    public function testEachCallIsAClientSpanAndTheTraceparentGoesOnlyToTargets(): void
    {
        Tracing::start(['trace_propagation_targets' => ['api.example.com', '*.internal.example']]);
        $http = $this->guzzle([new Response(200), new Response(201), new Response(204)]);
        $root = Globals::tracerProvider()->getTracer('app')->spanBuilder('request')->startSpan();
        $scope = $root->activate();
        $http->get('https://api.example.com/orders?token=must-not-leak&page=2');
        $http->post('https://payments.internal.example/charge');
        $http->get('https://user:secret@example.com/thing');
        $scope->detach();
        $root->end();

        self::assertTrue($this->seen[0]->hasHeader('traceparent'));
        self::assertStringContainsString($root->getContext()->getTraceId(), $this->seen[0]->getHeaderLine('traceparent'));
        self::assertTrue($this->seen[1]->hasHeader('traceparent'));
        self::assertFalse($this->seen[2]->hasHeader('traceparent'), 'another company does not receive the trace id');

        $calls = array_values(array_filter($this->spans(), static fn ($s) => $s['kind'] === 3));
        self::assertSame(['GET', 'POST', 'GET'], array_column($calls, 'name'));
        self::assertSame('https://api.example.com/orders?token=[redacted]&page=2', $calls[0]['attrs']['url.full']);
        self::assertSame(['api.example.com', '443', '200'], [$calls[0]['attrs']['server.address'], $calls[0]['attrs']['server.port'], $calls[0]['attrs']['http.response.status_code']]);
        self::assertSame('https://example.com/thing', $calls[2]['attrs']['url.full'], 'without the password from the URL');
        self::assertSame($root->getContext()->getSpanId(), $calls[0]['parentSpanId']);
        self::assertStringNotContainsString('must-not-leak', (string) json_encode($this->http->requests));
    }

    public function testTheMiddlewareTargetsWinAndWithoutTargetsNobodyGetsIt(): void
    {
        Tracing::start();
        $http = $this->guzzle([new Response(200), new Response(200)]);
        $http->get('https://api.example.com/a');
        $this->guzzle([new Response(200)], ['https://api.example.com/v2'])->get('https://api.example.com/v2/orders');
        self::assertFalse($this->seen[0]->hasHeader('traceparent'));
        self::assertTrue($this->seen[1]->hasHeader('traceparent'));
    }

    public function testErrorsKeepTheirBehaviorAndMarkTheSpan(): void
    {
        Tracing::start();
        $http = $this->guzzle([new Response(503), new ConnectException('no network', new Request('GET', 'https://api.example.com/b'))]);
        try {
            $http->get('https://api.example.com/a');
            self::fail('Guzzle throws the 503, as it would without Fita');
        } catch (ServerException $e) {
            self::assertSame(503, $e->getResponse()->getStatusCode());
        }
        try {
            $http->get('https://api.example.com/b');
            self::fail('Guzzle throws the connection failure, as it would without Fita');
        } catch (ConnectException $e) {
            self::assertSame('no network', $e->getMessage());
        }
        $calls = array_values(array_filter($this->spans(), static fn ($s) => $s['kind'] === 3));
        self::assertSame([2, 2], [$calls[0]['status']['code'], $calls[1]['status']['code']]);
        self::assertSame(['503', '503'], [$calls[0]['attrs']['http.response.status_code'], $calls[0]['attrs']['error.type']]);
        self::assertSame(ConnectException::class, $calls[1]['attrs']['error.type']);
    }

    public function testAsyncCallsEndWhenTheyFinish(): void
    {
        Tracing::start();
        $http = $this->guzzle([new Response(200), new Response(200)]);
        $promises = [$http->getAsync('https://a.example/1'), $http->getAsync('https://a.example/2')];
        \GuzzleHttp\Promise\Utils::unwrap($promises);
        self::assertCount(2, array_filter($this->spans(), static fn ($s) => $s['kind'] === 3));
    }

    public function testAHandlerThatThrowsOrAnswersOnTheSpotKeepsItsBehavior(): void
    {
        Tracing::start();
        $request = new Request('GET', 'https://api.example.com:8443/x');
        $error = new \LogicException('broke before the promise');
        $broken = Guzzle::middleware()(static fn () => throw $error);
        try {
            $broken($request, []);
            self::fail('the error reaches the app');
        } catch (\LogicException $seen) {
            self::assertSame($error, $seen);
        }
        self::assertSame('right away', Guzzle::middleware()(static fn (): string => 'right away')($request, []));
        $spans = $this->spans();
        self::assertSame([2, 0], array_map(static fn (array $s): int => $s['status']['code'], $spans));
        self::assertSame('LogicException', $spans[0]['attrs']['error.type']);
        self::assertSame('8443', $spans[0]['attrs']['server.port']);
        // a promise rejected without an error stays rejected, with the same reason
        $refused = Guzzle::middleware()(static fn () => Create::rejectionFor('no reason'))($request, []);
        self::assertInstanceOf(PromiseInterface::class, $refused);
        $reason = null;
        $refused->otherwise(static function (mixed $why) use (&$reason): void {
            $reason = $why;
        })->wait();
        self::assertSame('no reason', $reason);
    }

    public function testWithoutTracingTheCallGoesAsItCame(): void
    {
        $http = $this->guzzle([new Response(200)], ['api.example.com']);
        self::assertSame(200, $http->get('https://api.example.com/a')->getStatusCode());
        self::assertFalse($this->seen[0]->hasHeader('traceparent'));
        self::assertSame([], $this->spans());
    }

    public function testTheTargetsFollowTheContract(): void
    {
        $contract = self::load('targets.json');
        foreach ($contract['cases'] as $case) {
            self::assertSame($case['expected'], Targets::match(Targets::parse(self::patterns($case['targets'])), $case['url']), $case['name']);
        }
        self::assertTrue(Targets::match(['api.example.com:443'], 'https://api.example.com/'), 'the port of the scheme');
    }

    public function testWhereTheTargetsComeFromFollowsTheContract(): void
    {
        $log = (string) tempnam(sys_get_temp_dir(), 'fita');
        $before = ini_set('error_log', $log);
        try {
            foreach (self::load('targets.json')['env'] as $case) {
                file_put_contents($log, '');
                putenv($case['env'] === null ? 'FITA_TRACE_PROPAGATION_TARGETS' : 'FITA_TRACE_PROPAGATION_TARGETS=' . $case['env']);
                Tracing::shutdown();
                $this->client->close();
                Tracing::start(['trace_propagation_targets' => ['only.if.init.says.nothing']]);
                $this->start($case['code'] === null ? ['trace_propagation_targets' => []] : ['trace_propagation_targets' => $case['code']]);
                self::assertSame($case['expected'], Tracing::state()['targets'] ?? null, $case['name']);
                self::assertSame($case['warns'] ?? false, str_contains((string) file_get_contents($log), 'traceparent target ignored'), $case['name']);
            }
            putenv('FITA_TRACE_PROPAGATION_TARGETS');
            Tracing::shutdown();
            $this->client->close();
            Tracing::start(['trace_propagation_targets' => ['from.start']]);
            self::assertSame(['from.start'], Tracing::state()['targets'] ?? null, 'before init');
            $this->start([]);
            self::assertSame(['from.start'], Tracing::state()['targets'] ?? null);
        } finally {
            putenv('FITA_TRACE_PROPAGATION_TARGETS');
            ini_set('error_log', (string) $before);
            unlink($log);
        }
    }

    public function testTheAddressOfACallHidesWhatCanBeASecretInTheSpanAndInTheStep(): void
    {
        Tracing::start();
        $http = $this->guzzle([new Response(200), new Response(201)]);
        $this->client->withUser('u1', function () use ($http): void {
            $http->post('https://hooks.slack.com/services/T0/B0/abc?token=abc&page=2');
            $http->get('https://api.example.com/orders/7/3f2b8c1e-9a4d-4c2b-8e1f-0a9b7c6d5e4f');
            $this->client->captureError(new \RuntimeException('broke'));
        });
        [$slack, $orders] = $this->spans();
        self::assertSame('https://hooks.slack.com/[redacted]?token=[redacted]&page=2', $slack['attrs']['url.full']);
        self::assertSame('https://api.example.com/orders/7/[redacted]', $orders['attrs']['url.full']);
        self::assertSame([
            ['method' => 'POST', 'url' => 'https://hooks.slack.com/[redacted]', 'status_code' => 200],
            ['method' => 'GET', 'url' => 'https://api.example.com/orders/7/[redacted]', 'status_code' => 201],
        ], $this->steps());
    }

    public function testTheWholePathWhenTheAppAsksAndTheOlderNames(): void
    {
        $path = '/bot123456:AAHsecret/sendMessage';
        $call = static function () use ($path): void {
            Globals::tracerProvider()->getTracer('curl')->spanBuilder('POST')->setSpanKind(SpanKind::KIND_CLIENT)
                ->setAttributes(['http.url' => 'https://api.telegram.org' . $path, 'http.target' => $path . '?a=1', 'net.peer.name' => 'api.telegram.org'])->startSpan()->end();
            Globals::tracerProvider()->getTracer('curl')->spanBuilder('GET')->setSpanKind(SpanKind::KIND_CLIENT)
                ->setAttributes(['url.path' => $path, 'server.address' => 'api.telegram.org'])->startSpan()->end();
        };
        Tracing::start();
        $call();
        [$old, $new] = array_column($this->spans(), 'attrs');
        self::assertSame(['https://api.telegram.org/[redacted]', '/[redacted]?a=1', '/[redacted]'], [$old['http.url'], $old['http.target'], $new['url.path']]);
        $this->http->requests = [];
        $this->start(['breadcrumbs' => ['full_paths' => true]]);
        $call();
        self::assertSame($path, $this->spans()[1]['attrs']['url.path']);
    }

    public function testWithoutTracingTheCallIsStillAStep(): void
    {
        $http = $this->guzzle([new Response(204), new ConnectException('down', new Request('GET', '/'))]);
        $this->client->withUser('u1', function () use ($http): void {
            $http->get('https://api.example.com/a?b=1');
            try {
                $http->get('https://api.example.com/b');
                self::fail('the error belongs to the app');
            } catch (ConnectException) {
            }
            $this->client->captureError(new \RuntimeException('broke'));
        });
        self::assertSame([], $this->spans());
        self::assertSame([
            ['method' => 'GET', 'url' => 'https://api.example.com/a', 'status_code' => 204],
            ['method' => 'GET', 'url' => 'https://api.example.com/b'],
        ], $this->steps());
    }

    /** @return list<array<string, mixed>> the calls among the last steps of the error that was sent */
    private function steps(): array
    {
        $event = json_decode(explode("\n", (string) $this->http->to('/api/1/envelope/')[0]['body'])[2], true);

        return array_column($event['breadcrumbs']['values'], 'data');
    }

    public function testTargetsMatchHostsSubdomainsPrefixesAndRegex(): void
    {
        $t = Targets::parse(['API.example.com', '*.internal.example', 'https://site.example/v2', ['regex' => '#^http://10\.\d+\.\d+\.\d+/#']]);
        self::assertTrue(Targets::match($t, 'https://api.example.com/x'));
        self::assertFalse(Targets::match($t, 'https://api.example.com.other.site/x'));
        self::assertTrue(Targets::match($t, 'https://a.b.internal.example/x'));
        self::assertFalse(Targets::match($t, 'https://internal.example/x'));
        self::assertTrue(Targets::match($t, 'https://site.example/v2/orders'));
        self::assertTrue(Targets::match($t, 'https://site.example/v2'));
        self::assertFalse(Targets::match($t, 'https://site.example/v2x'));
        self::assertFalse(Targets::match($t, 'https://site.example.evil/v2'));
        self::assertTrue(Targets::match($t, 'http://10.0.0.7/x'));
        self::assertFalse(Targets::match([], 'https://api.example.com/x'));
        self::assertSame(['a.example', 'b.example'], Targets::parse('a.example, b.example'));
    }
}
