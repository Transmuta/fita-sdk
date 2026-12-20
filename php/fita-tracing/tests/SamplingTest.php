<?php

declare(strict_types=1);

namespace FitaSh\Tracing\Tests;

use FitaSh\Client;
use FitaSh\Tests\Support\FakeHttp;
use FitaSh\Tracing\Sampler;
use FitaSh\Tracing\SpanProcessor;
use FitaSh\Tracing\Tracing;
use OpenTelemetry\API\Globals;
use OpenTelemetry\API\Trace\Span;
use OpenTelemetry\API\Trace\SpanContext;
use OpenTelemetry\API\Trace\SpanInterface;
use OpenTelemetry\API\Trace\SpanKind;
use OpenTelemetry\API\Trace\StatusCode;
use OpenTelemetry\API\Trace\TraceFlags;
use OpenTelemetry\API\Trace\TracerInterface;
use OpenTelemetry\Context\Context;
use OpenTelemetry\Context\ContextInterface;
use OpenTelemetry\SDK\Common\Attribute\Attributes;
use OpenTelemetry\SDK\Resource\ResourceInfoFactory;
use OpenTelemetry\SDK\Trace\SamplingResult;
use OpenTelemetry\SDK\Trace\TracerProvider;
use PHPUnit\Framework\TestCase;

/**
 * "A request with an error always becomes a full trace": with a sampling fraction below 1, a trace that was not
 * sampled waits for the root span, and is sent in full only if it had an error.
 */
final class SamplingTest extends TestCase
{
    private const KEY = 'fita_br_sec_test1234567890';

    private FakeHttp $http;
    private ?Client $client = null;
    private ?TracerProvider $provider = null;

    protected function tearDown(): void
    {
        $this->provider?->shutdown();
        Tracing::shutdown();
        $this->client?->close(0.1);
        putenv('FITA_SAMPLE_RATE');
    }

    /** @param array<string, mixed> $init */
    private function start(array $init = [], array $tracing = []): Client
    {
        $this->http = new FakeHttp();
        $this->client = new Client(['http' => $this->http, 'mode' => 'cli', 'writer' => static fn () => null]);
        $this->client->init($init + ['key' => self::KEY, 'host' => 'http://127.0.0.1:9', 'cache_dir' => false, 'flush_on_exit' => false, 'php_errors' => false, 'capture_uncaught' => false]);
        Tracing::start($tracing);

        return $this->client;
    }

    /** @return list<string> the names of the spans that were sent */
    private function sent(): array
    {
        $this->client->flush();
        $names = [];
        foreach ($this->http->to('/v1/traces') as $r) {
            foreach (json_decode((string) $r['body'], true)['resourceSpans'] as $rs) {
                foreach ($rs['scopeSpans'] as $ss) {
                    foreach ($ss['spans'] as $s) {
                        $names[] = $s['name'];
                    }
                }
            }
        }
        sort($names);

        return $names;
    }

    /** A request with a child span; `$fail` says how it fails. */
    private function request(string $name, ?\Closure $fail = null): void
    {
        $c = $this->client;
        Tracing::request(['REQUEST_METHOD' => 'GET', 'REQUEST_URI' => '/' . $name], static function () use ($name, $fail, $c) {
            $child = Globals::tracerProvider()->getTracer('app')->spanBuilder($name . '-db')->startSpan();
            $scope = $child->activate();
            if ($fail !== null) {
                $fail($c, $child);
            }
            $scope->detach();
            $child->end();

            return null;
        });
    }

    public function testWithRateZeroTheRequestWithErrorArrivesWholeAndTheOtherDoesNot(): void
    {
        $this->start(['sample_rate' => 0]);
        $this->request('no-error');
        $this->request('with-error', static fn (Client $c) => $c->captureError(new \RuntimeException('gateway down')));
        self::assertSame(['GET', 'with-error-db'], $this->sent());
    }

    public function testAnErrorStatusOrAnErrorTypeAlsoKeepsTheTrace(): void
    {
        $this->start(['sample_rate' => 0]);
        $this->request('status', static fn ($c, $span) => $span->setStatus(StatusCode::STATUS_ERROR));
        $this->request('type', static fn ($c, $span) => $span->setAttribute('error.type', 'timeout'));
        self::assertSame(['GET', 'GET', 'status-db', 'type-db'], $this->sent());
    }

    public function testWithRateOneNothingWaits(): void
    {
        $this->start(['sample_rate' => 1]);
        $span = Globals::tracerProvider()->getTracer('app')->spanBuilder('loose')->startSpan();
        $child = Globals::tracerProvider()->getTracer('app')->spanBuilder('child')->setParent($span->storeInContext(Context::getCurrent()))->startSpan();
        $child->end();
        // the child went out without waiting for the root
        self::assertSame(['child'], $this->sent());
        $span->end();
    }

    public function testTheEnvironmentWinsOverInitAndInitOverTheTracingOption(): void
    {
        $this->start(['sample_rate' => 0], ['sample_rate' => 1]);
        $this->request('init-zero');
        self::assertSame([], $this->sent(), 'init (0) wins over Tracing::start (1)');
        Tracing::shutdown();
        $this->client->close(0.1);

        putenv('FITA_SAMPLE_RATE=1');
        $this->start(['sample_rate' => 0]);
        $this->request('env-one');
        self::assertSame(['GET', 'env-one-db'], $this->sent(), 'FITA_SAMPLE_RATE (1) wins over init (0)');
    }

    public function testATraceWithTooManySpansIsDecidedThere(): void
    {
        $this->start(['sample_rate' => 0]);
        $tracer = Globals::tracerProvider()->getTracer('app');
        $root = $tracer->spanBuilder('root')->startSpan();
        $ctx = $root->storeInContext(Context::getCurrent());
        for ($i = 0; $i <= SpanProcessor::HELD_SPANS + 5; $i++) {
            $tracer->spanBuilder('n' . $i)->setParent($ctx)->startSpan()->end();
        }
        $root->end();
        // no error up to the cap: decided right there, and nothing is sent, not even the root afterwards
        self::assertSame([], $this->sent());
    }

    /**
     * A `TracerProvider` just for the test, with a fraction of 0 and the given caps, which sends through the client from
     * `start`.
     *
     * @param array{spans?: int, traces?: int, total?: int, seconds?: float} $limits
     */
    private function own(array $limits = []): TracerInterface
    {
        $this->start(['sample_rate' => 0]);
        $this->provider = new TracerProvider([new SpanProcessor($limits)], new Sampler(static fn (): float => 0.0), ResourceInfoFactory::emptyResource());

        return $this->provider->getTracer('test');
    }

    private static function child(TracerInterface $tracer, SpanInterface $parent, string $name, int $kind = SpanKind::KIND_INTERNAL): SpanInterface
    {
        return $tracer->spanBuilder($name)->setSpanKind($kind)->setParent($parent->storeInContext(Context::getRoot()))->startSpan();
    }

    public function testTheCapsAreTheSameInEveryLanguage(): void
    {
        self::assertSame(1000, SpanProcessor::HELD_SPANS);
        self::assertSame(1000, SpanProcessor::HELD_TRACES);
        self::assertSame(50000, SpanProcessor::HELD_TOTAL);
        self::assertSame(60.0, SpanProcessor::HELD_SECONDS);
    }

    public function testTheDrawFollowsTheContract(): void
    {
        // the file in the repository, not a copy: the threshold is the same in every language
        $contract = json_decode((string) file_get_contents(__DIR__ . '/../../../contract/traces.json'), true);
        self::assertNotEmpty($contract['cases']);
        foreach ($contract['cases'] as $case) {
            $sampler = new Sampler(static fn (): float => (float) $case['rate']);
            $decision = $sampler->shouldSample(Context::getRoot(), $case['trace_id'], 'x', SpanKind::KIND_SERVER, Attributes::create([]), [])->getDecision();
            self::assertSame(
                $case['expected'] ? SamplingResult::RECORD_AND_SAMPLE : SamplingResult::RECORD_ONLY,
                $decision,
                $case['trace_id'] . ' with ' . $case['rate'] . ': ' . ($case['note'] ?? ''),
            );
        }
    }

    public function testTheMarkFromOutsideDoesNotDecideButTheParentInThisProcessDoes(): void
    {
        $id = 'ffffffffffffffffffff000000000000';
        $parent = static function (bool $remote, int $flags) use ($id): ContextInterface {
            $ctx = $remote ? SpanContext::createFromRemoteParent($id, '00f067aa0ba902b7', $flags) : SpanContext::create($id, '00f067aa0ba902b7', $flags);

            return Span::wrap($ctx)->storeInContext(Context::getRoot());
        };
        $decide = static fn (float $rate, ContextInterface $ctx): int => (new Sampler(static fn (): float => $rate))
            ->shouldSample($ctx, $id, 'x', SpanKind::KIND_SERVER, Attributes::create([]), [])->getDecision();

        // the browser sets the flag on every traceparent: with a fraction of 0, a trace from outside is not sampled
        self::assertSame(SamplingResult::RECORD_ONLY, $decide(0.0, $parent(true, TraceFlags::SAMPLED)));
        // and without the flag, with a fraction of 1, it is
        self::assertSame(SamplingResult::RECORD_AND_SAMPLE, $decide(1.0, $parent(true, TraceFlags::DEFAULT)));
        // the child of a span in this process follows its parent, whatever the fraction
        self::assertSame(SamplingResult::RECORD_AND_SAMPLE, $decide(0.0, $parent(false, TraceFlags::SAMPLED)));
        self::assertSame(SamplingResult::RECORD_ONLY, $decide(1.0, $parent(false, TraceFlags::DEFAULT)));
    }

    public function testTheTraceparentFromOutsideDoesNotDecideTheRequest(): void
    {
        $this->start(['sample_rate' => 0]);
        // flagged by the caller, but not sampled and without an error: not sent
        Tracing::request(['REQUEST_METHOD' => 'GET', 'REQUEST_URI' => '/', 'HTTP_TRACEPARENT' => '00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01'], static fn () => null);
        self::assertSame([], $this->sent());
        Tracing::shutdown();
        $this->client->close(0.1);

        $this->start(['sample_rate' => 1]);
        // without the caller's flag, but sampled here: sent
        Tracing::request(['REQUEST_METHOD' => 'GET', 'REQUEST_URI' => '/', 'HTTP_TRACEPARENT' => '00-0af7651916cd43dd8448eb211c80319d-b7ad6b7169203331-00'], static fn () => null);
        self::assertSame(['GET'], $this->sent());
    }

    public function testEachFormOfErrorKeepsTheTraceAndTheClient5xxDoesNot(): void
    {
        $tracer = $this->own();
        $forms = [
            'status' => [SpanKind::KIND_INTERNAL, static fn (SpanInterface $s) => $s->setStatus(StatusCode::STATUS_ERROR)],
            'type' => [SpanKind::KIND_INTERNAL, static fn (SpanInterface $s) => $s->setAttribute('error.type', 'timeout')],
            'exception' => [SpanKind::KIND_INTERNAL, static fn (SpanInterface $s) => $s->addEvent('exception')],
            'server' => [SpanKind::KIND_SERVER, static fn (SpanInterface $s) => $s->setAttribute('http.response.status_code', 502)],
            'server-old' => [SpanKind::KIND_SERVER, static fn (SpanInterface $s) => $s->setAttribute('http.status_code', 500)],
            // what is not an error: a 404 from the server, a 5xx the app received from another service, another event
            'server-404' => [SpanKind::KIND_SERVER, static fn (SpanInterface $s) => $s->setAttribute('http.response.status_code', 404)],
            'client-503' => [SpanKind::KIND_CLIENT, static fn (SpanInterface $s) => $s->setAttribute('http.response.status_code', 503)],
            'event' => [SpanKind::KIND_INTERNAL, static fn (SpanInterface $s) => $s->addEvent('log')],
        ];
        foreach ($forms as $name => [$kind, $mark]) {
            $root = $tracer->spanBuilder($name)->startSpan();
            $child = self::child($tracer, $root, $name . '-child', $kind);
            $mark($child);
            $child->end();
            $root->end();
        }
        self::assertSame([
                'exception', 'exception-child', 'server', 'server-child', 'server-old', 'server-old-child',
                'status', 'status-child', 'type', 'type-child',
        ], $this->sent());
    }

    public function testTheCapOfSpansHeldInAllDropsTheOldestTraces(): void
    {
        $tracer = $this->own(['total' => 3]);
        $log = (string) tempnam(sys_get_temp_dir(), 'fita-warning');
        $previous = ini_set('error_log', $log);
        try {
            (new \ReflectionProperty(SpanProcessor::class, 'warned'))->setValue(null, []);
            $r1 = $tracer->spanBuilder('r1')->startSpan();
            $r2 = $tracer->spanBuilder('r2')->startSpan();
            self::child($tracer, $r1, 'a')->end();
            self::child($tracer, $r1, 'b')->end();
            self::child($tracer, $r2, 'c')->end();
            // the fourth span held goes over the cap: the oldest trace (r1) is left out
            self::child($tracer, $r2, 'd')->end();
            $r1->setStatus(StatusCode::STATUS_ERROR);
            $r1->end();
            self::assertSame([], $this->sent(), 'r1 was already left out, even with the error afterwards');
            $e = self::child($tracer, $r2, 'e');
            $e->setStatus(StatusCode::STATUS_ERROR);
            $e->end();
            $r2->end();
            self::assertSame(['c', 'd', 'e', 'r2'], $this->sent());
            self::assertStringContainsString('more than 3 spans held', (string) file_get_contents($log));
        } finally {
            ini_set('error_log', $previous === false ? '' : $previous);
            @unlink($log);
        }
    }

    public function testACapPassedAfterAnErrorStillSendsTheTrace(): void
    {
        $tracer = $this->own(['spans' => 2]);
        $root = $tracer->spanBuilder('root')->startSpan();
        $first = self::child($tracer, $root, 'error');
        $first->setStatus(StatusCode::STATUS_ERROR);
        $first->end();
        for ($i = 0; $i < 5; $i++) {
            self::child($tracer, $root, 'n' . $i)->end();
        }
        $root->end();
        self::assertSame(['error', 'n0', 'n1', 'n2', 'n3', 'n4', 'root'], $this->sent());
    }

    public function testACapPassedBeforeAnErrorKeepsTheTraceOut(): void
    {
        $tracer = $this->own(['spans' => 2, 'traces' => 1]);
        $root = $tracer->spanBuilder('root')->startSpan();
        for ($i = 0; $i < 3; $i++) {
            self::child($tracer, $root, 'n' . $i)->end();
        }
        $late = self::child($tracer, $root, 'late');
        $late->setStatus(StatusCode::STATUS_ERROR);
        $late->end();
        $root->end();
        self::assertSame([], $this->sent(), 'decided at the cap, with no error up to that point');
    }

    public function testTooManyTracesWaitingDropsTheOldest(): void
    {
        $tracer = $this->own(['traces' => 2]);
        $log = ini_set('error_log', '/dev/null');
        try {
            $roots = [];
            foreach (['r1', 'r2', 'r3'] as $name) {
                $roots[$name] = $tracer->spanBuilder($name)->startSpan();
                self::child($tracer, $roots[$name], $name . '-child')->end();
            }
            foreach ($roots as $root) {
                $root->setStatus(StatusCode::STATUS_ERROR);
                $root->end();
            }
        } finally {
            ini_set('error_log', (string) $log);
        }
        self::assertSame(['r2', 'r2-child', 'r3', 'r3-child'], $this->sent());
    }

    public function testATraceWhoseRootNeverEndsLeavesTheMemory(): void
    {
        $tracer = $this->own(['seconds' => 0.02]);
        $log = ini_set('error_log', '/dev/null');
        try {
            $stuck = $tracer->spanBuilder('stuck')->startSpan();
            self::child($tracer, $stuck, 'child')->end();
            usleep(30000);
            $other = $tracer->spanBuilder('other')->startSpan();
            $other->end();
            $stuck->setStatus(StatusCode::STATUS_ERROR);
            $stuck->end();
        } finally {
            ini_set('error_log', (string) $log);
        }
        self::assertSame([], $this->sent(), 'already decided: out');
    }

    public function testTheRateOfTheTracingPackageIsTheLastOneToAsk(): void
    {
        $this->start([], ['sample_rate' => 0]);
        $this->request('no-error');
        self::assertSame([], $this->sent());
        // a number that cannot be used, and a faulty sampler: samples everything
        Tracing::shutdown();
        $this->start([], ['sample_rate' => INF]);
        $this->request('everything');
        self::assertSame(['GET', 'everything-db'], $this->sent());
        $broken = new Sampler(static fn () => throw new \RuntimeException('fault'));
        $decision = $broken->shouldSample(Context::getRoot(), str_repeat('f', 32), 'x', SpanKind::KIND_SERVER, Attributes::create([]), []);
        self::assertSame(SamplingResult::RECORD_AND_SAMPLE, $decision->getDecision());
        self::assertFalse(Sampler::sampled('short', 0.5));
    }
}
