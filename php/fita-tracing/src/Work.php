<?php

declare(strict_types=1);

namespace FitaSh\Tracing;

use OpenTelemetry\API\Trace\Propagation\TraceContextPropagator;
use OpenTelemetry\API\Trace\Span;
use OpenTelemetry\API\Trace\SpanInterface;
use OpenTelemetry\API\Trace\SpanKind;
use OpenTelemetry\Context\Context;
use OpenTelemetry\Context\ScopeInterface;

/**
 * The span of a piece of work outside the request: a job of the queue, which continues the trace of whoever sent it
 * (the `traceparent` travels with the job, always: the queue belongs to the app), or a task of the scheduler. Never
 * throws.
 *
 * @internal for the framework integrations
 */
final class Work
{
    private function __construct(private readonly SpanInterface $span, private readonly ScopeInterface $scope)
    {
    }

    /** What travels with the job, or `null` outside a trace. */
    public static function traceparent(): ?string
    {
        try {
            if (Tracing::state() === null || !Span::getCurrent()->getContext()->isValid()) {
                return null;
            }
            $carrier = [];
            TraceContextPropagator::getInstance()->inject($carrier);
            $traceparent = $carrier['traceparent'] ?? null;

            return is_string($traceparent) ? $traceparent : null;
        } catch (\Throwable) {
            return null;
        }
    }

    /**
     * Opens the span. `$traceparent` is what came with the job; without it, the span continues the trace around it.
     *
     * @param SpanKind::KIND_* $kind
     * @param array<string, string|int> $attributes
     */
    public static function start(string $name, int $kind, array $attributes, mixed $traceparent = null): ?self
    {
        try {
            $state = Tracing::state();
            if ($state === null) {
                return null;
            }
            $span = $state['tracer']->spanBuilder($name !== '' ? $name : 'job')
                ->setParent(is_string($traceparent) ? TraceContextPropagator::getInstance()->extract(['traceparent' => $traceparent]) : Context::getCurrent())
                ->setSpanKind($kind)
                ->setAttributes($attributes)
                ->startSpan();

            return new self($span, $span->activate());
        } catch (\Throwable) {
            // the work runs without the span
            return null;
        }
    }

    public function fail(mixed $error): void
    {
        if ($error instanceof \Throwable) {
            $this->span->setAttribute('error.type', get_class($error));
            TracingBridge::fail($this->span, $error);
        }
    }

    public function end(): void
    {
        try {
            $this->scope->detach();
            $this->span->end();
        } catch (\Throwable) {
            // the work is already over, and a span that did not close is not its problem
        }
    }
}
