<?php

declare(strict_types=1);

namespace FitaSh\Tracing;

use FitaSh\Internal\DriverMessage;
use FitaSh\Internal\Errors;
use FitaSh\Internal\Promises;
use FitaSh\Internal\TracingBridge as Contract;
use OpenTelemetry\API\Trace\Span;
use OpenTelemetry\API\Trace\SpanInterface;
use OpenTelemetry\API\Trace\StatusCode;
use OpenTelemetry\API\Trace\TracerInterface;

/**
 * The link with the main package: which span is active, the flag, the user and the error, and the SDK's sending outside
 * tracing.
 *
 * @internal
 */
final class TracingBridge implements Contract
{
    /** How many SDK sends are in progress: spans created inside them are left out. */
    public static int $suppressing = 0;

    /** @param \Closure(bool): void $onFlush */
    public function __construct(private readonly SpanProcessor $processor, private readonly TracerInterface $tracer, private readonly \Closure $onFlush)
    {
    }

    public function current(): ?array
    {
        $ctx = Span::getCurrent()->getContext();
        if (!$ctx->isValid()) {
            return null;
        }

        return [$ctx->getTraceId(), $ctx->getSpanId()];
    }

    /**
     * Writes to the active span and to the request's root span, which is how Fita lists it.
     *
     * @param \Closure(SpanInterface): mixed $fn
     */
    private function onActive(\Closure $fn): void
    {
        $span = Span::getCurrent();
        if (!$span->isRecording()) {
            return;
        }
        $fn($span);
        $root = $this->processor->root($span->getContext()->getTraceId());
        if ($root !== null && $root !== $span && $root->getContext()->getSpanId() !== $span->getContext()->getSpanId() && !$root->hasEnded()) {
            $fn($root);
        }
    }

    public function onFlag(string $name, string $variant): void
    {
        $this->onActive(static fn (SpanInterface $s) => $s->setAttribute('flag.' . $name, $variant));
    }

    public function onUser(string $id): void
    {
        $this->onActive(static fn (SpanInterface $s) => $s->setAttribute('enduser.id', $id));
    }

    public function onError(mixed $error): void
    {
        $span = Span::getCurrent();
        if ($span->isRecording()) {
            self::fail($span, $error);
        }
    }

    /**
     * The error on the span, without the source code or the function arguments (OpenTelemetry's `recordException` can
     * write the arguments, when PHP keeps them).
     */
    public static function fail(SpanInterface $span, mixed $error): void
    {
        try {
            if ($error instanceof \Throwable) {
                $message = DriverMessage::of($error);
                $span->addEvent('exception', [
                    'exception.type' => get_class($error),
                    'exception.message' => $message,
                    'exception.stacktrace' => Errors::stackText($error),
                ]);
                $span->setStatus(StatusCode::STATUS_ERROR, $message);
            } else {
                $span->setStatus(StatusCode::STATUS_ERROR, is_string($error) ? $error : null);
            }
        } catch (\Throwable) {
            // the error has already gone to Fita: only the mark on the span is lost
        }
    }

    public function span(string $name, callable $fn, array $attributes): mixed
    {
        $scope = null;
        try {
            $span = $this->tracer->spanBuilder($name !== '' ? $name : 'span')->setAttributes($attributes)->startSpan();
            $scope = $span->activate();
        } catch (\Throwable) {
            // the work runs without its span
            return $fn();
        }
        try {
            $result = $fn();
        } catch (\Throwable $error) {
            self::fail($span, $error);
            self::close($span);

            throw $error;
        } finally {
            try {
                $scope->detach();
            } catch (\Throwable) {
                // the span around stays as OpenTelemetry left it
            }
        }
        Promises::follow($result, static fn () => self::close($span), static function (mixed $reason) use ($span): void {
            self::fail($span, $reason);
            self::close($span);
        });

        return $result;
    }

    private static function close(SpanInterface $span): void
    {
        try {
            $span->end();
        } catch (\Throwable) {
            // the work is already done
        }
    }

    public function suppress(callable $fn): mixed
    {
        self::$suppressing++;
        try {
            return $fn();
        } finally {
            self::$suppressing--;
        }
    }

    public function flush(bool $ending): void
    {
        ($this->onFlush)($ending);
        $this->processor->flushWaiting();
    }
}
