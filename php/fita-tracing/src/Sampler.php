<?php

declare(strict_types=1);

namespace FitaSh\Tracing;

use OpenTelemetry\API\Trace\Span;
use OpenTelemetry\Context\ContextInterface;
use OpenTelemetry\SDK\Common\Attribute\AttributesInterface;
use OpenTelemetry\SDK\Trace\SamplerInterface;
use OpenTelemetry\SDK\Trace\SamplingResult;

/**
 * Fita's sampling: it records every span, and sampling only decides the `sampled` flag. The processor sends a
 * sampled trace right away, and holds the others until the root span ends, so as to send in full any trace that had
 * an error ("a request with an error always becomes a full trace").
 *
 * The child of a span in this process follows its parent. With no parent, or with one that comes from outside (the
 * caller's `traceparent`), sampling is based on the `trace_id`, with the same threshold in every language
 * (`contract/traces.json`, in fita-sdk): two services with the same fraction make the same decision. The `sampled`
 * flag that comes from outside does not decide: browsers and phones send every `traceparent` with it set. The
 * fraction is read at the time of each trace: `FITA_SAMPLE_RATE`, the one from `Fita::init`, the one from
 * `Tracing::start`, or 1.
 *
 * @internal
 */
final class Sampler implements SamplerInterface
{
    /** 2^52: the last 13 hexadecimal digits of the `trace_id` fit exactly in a float. */
    private const SPACE = 4503599627370496.0;

    /** @param \Closure(): float $rate */
    public function __construct(private readonly \Closure $rate)
    {
    }

    /** @param AttributesInterface<string, mixed> $attributes */
    public function shouldSample(
        ContextInterface $parentContext,
        string $traceId,
        string $spanName,
        int $spanKind,
        AttributesInterface $attributes,
        array $links,
    ): SamplingResult {
        $parent = Span::fromContext($parentContext)->getContext();
        if ($parent->isValid() && !$parent->isRemote()) {
            return new SamplingResult(
                $parent->isSampled() ? SamplingResult::RECORD_AND_SAMPLE : SamplingResult::RECORD_ONLY,
                [],
                $parent->getTraceState(),
            );
        }
        try {
            $rate = ($this->rate)();
        } catch (\Throwable) {
            $rate = 1.0;
        }

        return new SamplingResult(
            self::sampled($traceId, $rate) ? SamplingResult::RECORD_AND_SAMPLE : SamplingResult::RECORD_ONLY,
            [],
            $parent->isValid() ? $parent->getTraceState() : null,
        );
    }

    /**
     * The threshold: the last 13 hexadecimal digits of the `trace_id` (52 bits) become the number n, and the trace is
     * sampled if n < fraction × 2^52. A fraction of 1 or more samples everything; 0 or less, nothing.
     */
    public static function sampled(string $traceId, float $rate): bool
    {
        if ($rate >= 1.0) {
            return true;
        }
        if (!($rate > 0.0)) {
            return false;
        }
        $tail = substr($traceId, -13);
        if (strlen($tail) !== 13 || !ctype_xdigit($tail)) {
            return false;
        }

        return (float) hexdec($tail) < $rate * self::SPACE;
    }

    public function getDescription(): string
    {
        return 'FitaSampler';
    }
}
