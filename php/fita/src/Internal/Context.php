<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * What goes with everything inside a request (or a job, a `withUser`, a `withFields`): the fields, the last steps, the
 * device and the method the request came with, and the route that answered it.
 *
 * @internal
 */
final class Context
{
    /** The route's template (`/orders/{id}`), the page of an event tracked inside. */
    public ?string $route = null;

    /** @param array<array-key, mixed> $fields the ones from every `withFields` around */
    public function __construct(public readonly array $fields = [], public readonly Trail $trail = new Trail(), public readonly ?string $device = null, public readonly ?string $method = null)
    {
    }

    /**
     * The same request with more fields: the steps stay together.
     *
     * @param array<array-key, mixed> $fields the inner ones win
     */
    public function with(array $fields): self
    {
        $inner = new self(array_replace($this->fields, $fields), $this->trail, $this->device, $this->method);
        $inner->route = $this->route;

        return $inner;
    }
}
