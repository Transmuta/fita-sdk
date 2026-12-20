<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * Who what is happening now belongs to: the user of the innermost `withUser` or, outside it, the request's. Each
 * one remembers the variant of the flags it looked up, which goes in its logs and errors.
 *
 * @internal
 *
 * @phpstan-type User array{id: string, email?: string, name?: string, company?: string}
 * @phpstan-type Scope array{user: User, flags: array<string, string>}
 */
final class Scopes
{
    /** @var list<Scope> the `withUser` calls, one inside the other */
    private array $stack = [];

    /** @var Scope|null the request's user (outside `withUser`) */
    private ?array $request = null;

    /** @return Scope|null */
    public function current(): ?array
    {
        return $this->stack === [] ? $this->request : $this->stack[count($this->stack) - 1];
    }

    /** Enters a `withUser`. */
    public function enter(string $id): void
    {
        $this->stack[] = ['user' => ['id' => $id], 'flags' => []];
    }

    /** Leaves the innermost `withUser`. */
    public function leave(): void
    {
        array_pop($this->stack);
    }

    /** Changes the request's user; the same user again does not lose what is already known about them. */
    public function setRequest(string $id): void
    {
        if ($id === '') {
            $this->request = null;
        } elseif (($this->request['user']['id'] ?? null) !== $id) {
            $this->request = ['user' => ['id' => $id], 'flags' => []];
        }
    }

    /**
     * What `identify` said about `$id`, if that is the current user: it now counts for flags and errors.
     *
     * @param array<array-key, mixed> $traits
     */
    public function identify(string $id, array $traits): void
    {
        $scope = $this->current();
        if ($scope === null || $scope['user']['id'] !== $id) {
            return;
        }
        foreach (['email', 'name', 'company'] as $k) {
            if (is_string($traits[$k] ?? null) && $traits[$k] !== '') {
                $scope['user'][$k] = $traits[$k];
            }
        }
        $this->replace($scope);
    }

    /** The variant the current user got. */
    public function sawFlag(string $name, string $variant): void
    {
        $scope = $this->current();
        if ($scope !== null) {
            $scope['flags'][$name] = $variant;
            $this->replace($scope);
        }
    }

    /** @param Scope $scope */
    private function replace(array $scope): void
    {
        if ($this->stack !== []) {
            $this->stack[count($this->stack) - 1] = $scope;
        } else {
            $this->request = $scope;
        }
    }
}
