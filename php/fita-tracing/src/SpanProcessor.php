<?php

declare(strict_types=1);

namespace FitaSh\Tracing;

use FitaSh\Internal\Bridge;
use FitaSh\Internal\Routine;
use OpenTelemetry\API\Trace\SpanKind;
use OpenTelemetry\API\Trace\StatusCode;
use OpenTelemetry\Context\ContextInterface;
use OpenTelemetry\SDK\Common\Future\CancellationInterface;
use OpenTelemetry\SDK\Trace\ReadableSpanInterface;
use OpenTelemetry\SDK\Trace\ReadWriteSpanInterface;
use OpenTelemetry\SDK\Trace\SpanDataInterface;
use OpenTelemetry\SDK\Trace\SpanProcessorInterface;

/**
 * Fita's processor: it converts each span that ends to OTLP as JSON and hands it to the main package, which sends it
 * through the same queue, key and redaction, with no second network path.
 *
 * An app that already sets up its own OpenTelemetry adds this processor to its own `TracerProvider`, instead of
 * starting a second one:
 *
 * ```php
 * $provider = TracerProvider::builder()
 *     ->addSpanProcessor(new \FitaSh\Tracing\SpanProcessor())
 *     ->build();
 * ```
 *
 * Before `Fita::init`, it keeps up to 2,000 spans. It also keeps the root span of each trace in this process (the
 * request), to put the user and the variant on it. Spans created while the SDK itself is sending (an automatic curl
 * instrumentation, for example) are left out: the SDK's own sending does not become a span.
 *
 * The routine nobody is behind (the health probe, a static file: `ignore_paths`, `ignore_static_assets`) is left out
 * too, with everything it starts. The decision is taken when the request's span starts, and follows its descendants
 * by span id, never by the trace id: a later request that brings the same one from outside is traced as usual.
 *
 * A sampled trace goes out span by span. One that was not sampled (Fita's `Sampler` records everything and only
 * removes the `sampled` flag) waits here until the root span of this process ends, and is sent in full if any span had
 * an error; with no error, it is not sent. An error is the `ERROR` status, the `error.type` attribute, the `exception`
 * event or a server span with an HTTP status of 500 or above. The first span with an error decides the trace: what was
 * waiting goes out right away, and so does whatever ends afterwards.
 *
 * The wait has caps, the same in every language: 1,000 spans per trace, 1,000 traces, 50,000 spans held in total and
 * 60 s; the decision on the last 10,000 traces is remembered, for spans that end after the root. Past a cap, the trace
 * is decided by what has been seen so far (one that is waiting has had no error yet: it is left out), and the SDK warns
 * once per cap. `flush` does not send a trace that is still waiting.
 */
final class SpanProcessor implements SpanProcessorInterface
{
    private const MAX_WAITING = 2000;
    private const MAX_ROOTS = 10000;
    public const HELD_SPANS = 1000;
    public const HELD_TRACES = 1000;
    public const HELD_TOTAL = 50000;
    public const HELD_SECONDS = 60.0;
    private const DECIDED = 10000;
    private const MAX_IGNORED = 10000;

    /** The processor that the app (or `Tracing::start`) created last. */
    public static ?SpanProcessor $instance = null;

    public bool $enabled = true;

    /** @var \WeakMap<object, SpanProcessor>|null whose each span is, by its context: with this processor added twice, it goes once */
    private static ?\WeakMap $owners = null;

    /** @var array<string, ReadWriteSpanInterface> */
    private array $roots = [];

    /** @var array<string, true> the spans left out: the SDK's own sending, the routine, and what each one started */
    private array $ignored = [];

    /** @var list<SpanDataInterface> */
    private array $waiting = [];

    /** @var array<string, array{since: float, spans: list<SpanDataInterface>}> the traces that were not sampled, until the root ends */
    private array $held = [];

    /** The spans kept in `$held`, across all traces. */
    private int $heldCount = 0;

    private readonly int $maxSpans;
    private readonly int $maxTraces;
    private readonly int $maxTotal;
    private readonly float $maxSeconds;

    /** @var array<string, bool> what was decided for each trace (send or not), for spans that end after the root */
    private array $decided = [];

    /** @var array<string, true> */
    private static array $warned = [];

    /**
     * @param array{spans?: int, traces?: int, total?: int, seconds?: float} $limits the caps of the wait; without
     *     them, the ones every language uses (only tests change them)
     */
    public function __construct(array $limits = [])
    {
        $this->maxSpans = $limits['spans'] ?? self::HELD_SPANS;
        $this->maxTraces = $limits['traces'] ?? self::HELD_TRACES;
        $this->maxTotal = $limits['total'] ?? self::HELD_TOTAL;
        $this->maxSeconds = $limits['seconds'] ?? self::HELD_SECONDS;
        self::$instance = $this;
    }

    public function root(string $traceId): ?ReadWriteSpanInterface
    {
        return $this->roots[$traceId] ?? null;
    }

    public function onStart(ReadWriteSpanInterface $span, ContextInterface $parentContext): void
    {
        if (!$this->enabled) {
            return;
        }
        try {
            self::$owners ??= new \WeakMap();
            self::$owners[$span->getContext()] = $this;
            $ctx = $span->getContext();
            $parent = $span->getParentContext();
            $local = !$parent->isValid() || $parent->isRemote();
            if (TracingBridge::$suppressing > 0 || isset($this->ignored[$parent->getSpanId()]) || ($local && self::isRoutine($span))) {
                // kept after it ends: what it started may still start others
                $this->ignored[$ctx->getSpanId()] = true;
                if (count($this->ignored) > self::MAX_IGNORED) {
                    unset($this->ignored[array_key_first($this->ignored)]);
                }

                return;
            }
            if (!$local && $span->getKind() !== SpanKind::KIND_SERVER) {
                return;
            }
            $traceId = $ctx->getTraceId();
            if (isset($this->roots[$traceId])) {
                return;
            }
            if (count($this->roots) >= self::MAX_ROOTS) {
                $this->roots = [];
            }
            $this->roots[$traceId] = $span;
        } catch (\Throwable) {
            // without the root, the user and the variant only go on the active span
        }
    }

    public function onEnd(ReadableSpanInterface $span): void
    {
        if (!$this->enabled) {
            return;
        }
        try {
            $ctx = $span->getContext();
            if (isset($this->ignored[$ctx->getSpanId()])) {
                return;
            }
            $root = $this->roots[$ctx->getTraceId()] ?? null;
            if ($root !== null && $root->getContext()->getSpanId() === $ctx->getSpanId()) {
                unset($this->roots[$ctx->getTraceId()]);
            }
            if ((self::$owners[$ctx] ?? $this) !== $this) {
                return;
            }
            $data = $span->toSpanData();
            if ($ctx->isSampled()) {
                $this->deliver([$data]);

                return;
            }
            $batch = $this->hold($data);
            if ($batch !== []) {
                $this->deliver($batch);
            }
        } catch (\Throwable) {
            // tracing never takes the app down: a span that could not be converted is left out
        }
    }

    /** Is it a request to the health probe, to the metrics or to a static file? */
    private static function isRoutine(ReadWriteSpanInterface $span): bool
    {
        return $span->getKind() === SpanKind::KIND_SERVER && (Bridge::$sink?->routine() ?? new Routine())->covers(
            $span->getAttribute('http.request.method') ?? $span->getAttribute('http.method'),
            $span->getAttribute('url.path') ?? $span->getAttribute('http.target'),
        );
    }

    /**
     * Holds a span of a trace that was not sampled. Returns what goes out now: the whole trace on the first span with
     * an error, and after it each span that ends.
     *
     * @return list<SpanDataInterface>
     */
    private function hold(SpanDataInterface $span): array
    {
        $traceId = $span->getTraceId();
        if (array_key_exists($traceId, $this->decided)) {
            // a span that ends after the decision follows its trace
            return $this->decided[$traceId] ? [$span] : [];
        }
        $now = microtime(true);
        if (!isset($this->held[$traceId])) {
            $this->expire($now);
            if (count($this->held) >= $this->maxTraces) {
                $this->decide((string) array_key_first($this->held), false);
                self::warnOnce('traces', 'more than ' . $this->maxTraces . ' unsampled traces waiting to end at the same time: the oldest ones are not sent (they had no error up to that point).');
            }
            $this->held[$traceId] = ['since' => $now, 'spans' => []];
        }
        if (self::failed($span)) {
            $spans = [...$this->held[$traceId]['spans'], $span];
            $this->decide($traceId, true);

            return $spans;
        }
        $parent = $span->getParentContext();
        if (!$parent->isValid() || $parent->isRemote()) {
            // the root of this process ended with no error at all in the trace: it leaves memory without being sent
            $this->decide($traceId, false);

            return [];
        }
        if (count($this->held[$traceId]['spans']) >= $this->maxSpans) {
            $this->decide($traceId, false);
            self::warnOnce('spans', 'an unsampled trace went over ' . $this->maxSpans . ' spans before ending: it is not sent (it had no error up to that point).');

            return [];
        }
        $this->held[$traceId]['spans'][] = $span;
        $this->heldCount++;
        if ($this->heldCount > $this->maxTotal) {
            while ($this->heldCount > $this->maxTotal && $this->held !== []) {
                $this->decide((string) array_key_first($this->held), false);
            }
            self::warnOnce('total', 'more than ' . $this->maxTotal . ' spans held waiting for their traces to end: the oldest traces are not sent (they had no error up to that point).');
        }

        return [];
    }

    private function decide(string $traceId, bool $keep): void
    {
        $this->heldCount -= count($this->held[$traceId]['spans'] ?? []);
        unset($this->held[$traceId]);
        unset($this->decided[$traceId]);
        $this->decided[$traceId] = $keep;
        if (count($this->decided) > self::DECIDED) {
            unset($this->decided[array_key_first($this->decided)]);
        }
    }

    private function expire(float $now): void
    {
        foreach ($this->held as $traceId => $held) {
            if ($held['since'] > $now - $this->maxSeconds) {
                return;
            }
            $this->decide((string) $traceId, false);
            self::warnOnce('wait', 'an unsampled trace went more than ' . (int) $this->maxSeconds . ' s without its root span ending: it is not sent (it had no error up to that point).');
        }
    }

    /** Did the span have an error: the status, `error.type`, the `exception` event or a 5xx from the server? */
    private static function failed(SpanDataInterface $span): bool
    {
        $attributes = $span->getAttributes();
        if ($span->getStatus()->getCode() === StatusCode::STATUS_ERROR || $attributes->get('error.type') !== null) {
            return true;
        }
        foreach ($span->getEvents() as $event) {
            if ($event->getName() === 'exception') {
                return true;
            }
        }
        if ($span->getKind() !== SpanKind::KIND_SERVER) {
            return false;
        }
        $status = $attributes->get('http.response.status_code') ?? $attributes->get('http.status_code');

        return is_numeric($status) && (int) $status >= 500;
    }

    private static function warnOnce(string $topic, string $message): void
    {
        if (isset(self::$warned[$topic])) {
            return;
        }
        self::$warned[$topic] = true;
        try {
            error_log('[fita] ' . $message);
        } catch (\Throwable) {
            // not even the warning takes the app down
        }
    }

    /** @param list<SpanDataInterface> $spans */
    private function deliver(array $spans): void
    {
        try {
            $sink = Bridge::$sink;
            if ($sink === null) {
                array_push($this->waiting, ...$spans);
                if (count($this->waiting) > self::MAX_WAITING) {
                    $this->waiting = array_slice($this->waiting, -self::MAX_WAITING);
                }

                return;
            }
            $batch = $this->waiting !== [] ? array_merge($this->waiting, $spans) : $spans;
            $this->waiting = [];
            if ($batch === []) {
                return;
            }
            $r = $sink->resource();
            $resource = [
                'service.name' => $r['service'],
                'deployment.environment.name' => $r['env'],
                'telemetry.sdk.name' => 'fita-sh',
                'telemetry.sdk.language' => 'php',
                'telemetry.sdk.version' => Tracing::VERSION,
            ];
            if (($r['release'] ?? null) !== null) {
                $resource['service.version'] = $r['release'];
            }
            $clean = \Closure::fromCallable([$sink, 'clean']);
            $sink->sendSpans(Otlp::resourceSpans($batch, $resource, $clean, $sink->fullPaths()));
        } catch (\Throwable) {
            // the spans that could not be converted are lost, and the app carries on
        }
    }

    /** Delivers the spans that were waiting for `Fita::init`. */
    public function flushWaiting(): void
    {
        if ($this->waiting !== [] && Bridge::$sink !== null) {
            $this->deliver([]);
        }
    }

    public function forceFlush(?CancellationInterface $cancellation = null): bool
    {
        $this->flushWaiting();

        return true;
    }

    public function shutdown(?CancellationInterface $cancellation = null): bool
    {
        $this->flushWaiting();
        $this->roots = [];
        $this->held = [];
        $this->heldCount = 0;
        $this->decided = [];
        $this->ignored = [];

        return true;
    }
}
