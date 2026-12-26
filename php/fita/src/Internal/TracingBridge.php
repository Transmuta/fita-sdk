<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * What the tracing package offers the main one.
 *
 * @internal
 */
interface TracingBridge
{
    /**
     * The `[trace_id, span_id]` of the active span, or `null`.
     *
     * @return array{0: string, 1: string}|null
     */
    public function current(): ?array;

    /** The variant the current user got. */
    public function onFlag(string $name, string $variant): void;

    /** The current user changed. */
    public function onUser(string $id): void;

    /**
     * Runs `$fn` once, inside a span of its own when there is a way, and returns what it returns.
     *
     * @template T
     * @param callable(): T $fn
     * @param array<string, string|int|float|bool> $attributes
     * @return T
     */
    public function span(string $name, callable $fn, array $attributes): mixed;

    /** An error is going to Fita. */
    public function onError(mixed $error): void;

    /**
     * Runs `$fn` outside tracing: the SDK's own sending does not become a span.
     *
     * @template T
     * @param callable(): T $fn
     * @return T
     */
    public function suppress(callable $fn): mixed;

    /** Ends the request span (at its end) and delivers the spans that were waiting for `init`. */
    public function flush(bool $ending): void;
}
