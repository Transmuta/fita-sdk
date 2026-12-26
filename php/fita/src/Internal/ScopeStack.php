<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The `withUser` and `withFields` calls in progress, one inside the other, of the main code or of one fiber.
 *
 * @internal
 */
final class ScopeStack
{
    /**
     * @param list<UserScope> $users
     * @param list<Context> $contexts
     */
    public function __construct(public array $users = [], public array $contexts = [])
    {
    }
}
