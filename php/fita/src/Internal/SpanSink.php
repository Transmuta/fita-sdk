<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * What the main package offers the tracing one: the queue, the redaction and which service this is.
 *
 * @internal
 */
interface SpanSink
{
    /**
     * Puts an OTLP `resourceSpans` in the queue.
     *
     * @param array<string, mixed> $resourceSpans
     */
    public function sendSpans(array $resourceSpans): void;

    /**
     * The attributes without what must not leave the app.
     *
     * @param array<string, mixed> $attributes
     * @return array<string, mixed>
     */
    public function clean(array $attributes): array;

    /**
     * Who the app is, and the sampling fraction that `init` received.
     *
     * @return array{service: string, env: string, release: ?string, sample_rate: ?float}
     */
    public function resource(): array;

    /** The requests that do not become a trace (the health probe, a static file). */
    public function routine(): Routine;

    /** Does the address of an outgoing call keep its whole path? */
    public function fullPaths(): bool;

    /** Who gets the `traceparent`, as the app wrote it; `null` when it did not say. */
    public function propagationTargets(): mixed;

    /**
     * A request the app starts to make: returns what to call when it ends, with its status, or `null`.
     *
     * @return (\Closure(?int): void)|null
     */
    public function outgoing(string $method, string $url): ?\Closure;
}
