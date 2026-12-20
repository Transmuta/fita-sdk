<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The meeting point between the main package and the tracing one (`fita-sh/fita-tracing`).
 *
 * The main package knows nothing about OpenTelemetry: when traces are on, the tracing package puts
 * `$tracing` here (which span is active, and what to add to it), and the client puts `$sink` (the queue,
 * the redaction and which service this is). Without traces, `$tracing` is `null`, and each call from the
 * client does nothing.
 *
 * @internal
 */
final class Bridge
{
    public static ?TracingBridge $tracing = null;
    public static ?SpanSink $sink = null;

    /**
     * Calls the tracing package, if it is on, without ever letting one of its faults reach the app.
     *
     * @template T
     * @param \Closure(TracingBridge): T $fn
     * @return T|null
     */
    public static function tell(\Closure $fn): mixed
    {
        if (self::$tracing === null) {
            return null;
        }
        try {
            return $fn(self::$tracing);
        } catch (\Throwable) {
            return null;
        }
    }

    /**
     * Runs the SDK's own sending outside tracing: without this, each send would become a span, which would
     * become another send.
     *
     * @template T
     * @param \Closure(): T $fn
     * @return T
     */
    public static function quiet(\Closure $fn): mixed
    {
        if (self::$tracing === null) {
            return $fn();
        }
        try {
            return self::$tracing->suppress($fn);
        } catch (\Throwable) {
            return $fn();
        }
    }
}
