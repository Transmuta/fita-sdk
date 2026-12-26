<?php

declare(strict_types=1);

namespace FitaSh\Internal;

use FitaSh\Client;

/**
 * Where traces are delivered: `fita-sh/fita-tracing` converts the spans and sends them through here, with
 * the client's own key, redaction and queue.
 *
 * @internal
 */
final class ClientSink implements SpanSink
{
    public function __construct(private readonly Client $client)
    {
    }

    /**
     * Does this sink belong to this client? The client asks instead of keeping it: the two would point at each
     * other, and a dump of the client would go around in circles.
     */
    public function isOf(Client $client): bool
    {
        return $this->client === $client;
    }

    public function sendSpans(array $resourceSpans): void
    {
        $this->client->pushSpans($resourceSpans);
    }

    public function clean(array $attributes): array
    {
        return $this->client->cleanAttributes($attributes);
    }

    public function resource(): array
    {
        return $this->client->resource();
    }

    public function routine(): Routine
    {
        return $this->client->routine();
    }

    public function fullPaths(): bool
    {
        return $this->client->fullPaths();
    }

    public function propagationTargets(): mixed
    {
        return $this->client->propagationTargets();
    }

    public function outgoing(string $method, string $url): ?\Closure
    {
        return $this->client->outgoing($method, $url);
    }
}
