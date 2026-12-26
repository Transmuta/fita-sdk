<?php

declare(strict_types=1);

namespace FitaSh\Symfony;

use Symfony\Component\Messenger\Stamp\StampInterface;

/**
 * The trace a Messenger message was sent in: it travels with the message, and whoever handles it continues that trace.
 *
 * It implements Messenger's interface and is only loaded by an app that uses it.
 *
 * @internal
 */
final class TraceStamp implements StampInterface
{
    public function __construct(public readonly string $traceparent)
    {
    }
}
