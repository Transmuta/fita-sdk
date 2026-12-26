<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * A user of the moment, what the app said about them, and the variant of each flag they got.
 *
 * @internal
 *
 * @phpstan-import-type Traits from Person
 */
final class UserScope
{
    /** @var array<string, string> */
    public array $flags = [];

    /** @param Traits $traits */
    public function __construct(public readonly string $id, public array $traits = [])
    {
    }

    /**
     * What `identify` said joins what was already known: the new properties do not take the others away.
     *
     * @param Traits $traits
     */
    public function learn(array $traits): void
    {
        $properties = ($traits['properties'] ?? []) + ($this->traits['properties'] ?? []);
        $this->traits = ($properties === [] ? [] : ['properties' => $properties]) + $traits + $this->traits;
    }
}
