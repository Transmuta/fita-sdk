<?php

declare(strict_types=1);

namespace FitaSh\Tracing\Tests;

use FitaSh\Client;
use FitaSh\Tests\Support\FakeHttp;
use FitaSh\Tracing\Tracing;
use FitaSh\Tracing\Work;
use OpenTelemetry\API\Trace\Span;
use OpenTelemetry\API\Trace\SpanKind;
use PHPUnit\Framework\TestCase;

/** The span of a job, of a message and of a scheduled task. */
final class WorkTest extends TestCase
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

    /** @return array<string, array<string, mixed>> the spans that were sent, by name */
    private function spans(): array
    {
        $this->client->flush();
        $out = [];
        foreach ($this->http->to('/v1/traces') as $r) {
            foreach (json_decode((string) $r['body'], true)['resourceSpans'] as $rs) {
                $out += array_column($rs['scopeSpans'][0]['spans'], null, 'name');
            }
        }

        return $out;
    }

    public function testAJobContinuesTheTraceOfWhoeverSentItWithNoTargetNamed(): void
    {
        Tracing::start();
        self::assertNull(Work::traceparent(), 'outside a trace, nothing travels');
        $sent = Tracing::request(['REQUEST_METHOD' => 'POST'], static fn (): ?string => Work::traceparent());
        self::assertMatchesRegularExpression('/\A00-[0-9a-f]{32}-[0-9a-f]{16}-[0-9a-f]{2}\z/', (string) $sent);

        $work = Work::start('SendReceipt', SpanKind::KIND_CONSUMER, ['messaging.system' => 'x'], $sent);
        $this->client->info('in the job');
        $work?->fail(new \RuntimeException('the job broke'));
        $work?->end();
        self::assertFalse(Span::getCurrent()->getContext()->isValid(), 'closed');

        $spans = $this->spans();
        [$request, $job] = [$spans['POST'], $spans['SendReceipt']];
        self::assertSame([$request['traceId'], $request['spanId'], 5, 2], [$job['traceId'], $job['parentSpanId'], $job['kind'], $job['status']['code']]);
        self::assertSame($job['spanId'], $this->http->items('/v1/logs')[0]['span_id']);
    }

    public function testWhatCameWithTheJobMayBeAnything(): void
    {
        Tracing::start();
        foreach (['not a traceparent', ['x'], 7, null] as $i => $came) {
            $work = Work::start('job ' . $i, SpanKind::KIND_CONSUMER, [], $came);
            $work?->fail('not an error');
            $work?->end();
        }
        Work::start('', SpanKind::KIND_INTERNAL, [])?->end();
        $spans = $this->spans();
        self::assertSame(['job 0', 'job 1', 'job 2', 'job 3', 'job'], array_keys($spans));
        self::assertCount(5, array_unique(array_column($spans, 'traceId')));
        self::assertSame([0], array_values(array_unique(array_map(static fn (array $s): int => $s['status']['code'], $spans))));
    }

    public function testWithoutTracingThereIsNoSpan(): void
    {
        self::assertNull(Work::traceparent());
        self::assertNull(Work::start('job', SpanKind::KIND_CONSUMER, []));
    }
}
