<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * Who what is happening now belongs to, and what goes with it: the user of the innermost `withUser` or, outside it, the
 * request's; and the context (`Context`) of the innermost `withUser` or `withFields` or, outside them, the request's.
 *
 * On PHP-FPM the process is the request. A worker (Octane, a queue) goes through many, and each one starts from zero
 * (`beginWork`): one request's user, fields or steps never reach the next.
 *
 * Each fiber has its own `withUser` calls: two that take turns do not see each other's user.
 *
 * @internal
 *
 * @phpstan-import-type Traits from Person
 */
final class Scopes
{
    private ScopeStack $main;

    /** @var \WeakMap<object, ScopeStack> by fiber */
    private \WeakMap $fibers;

    /** The request's user and context, outside a `withUser`. */
    private ?UserScope $requestUser = null;
    private ?Context $request = null;

    /** @var array<int, array{0: ScopeStack, 1: ?UserScope, 2: ?Context}> what a job run inside a request set aside */
    private array $aside = [];

    /** @var \WeakMap<\Throwable, array{user: ?UserScope, context: ?Context, span: array{0: string, 1: string}|null}> */
    private \WeakMap $errors;

    public function __construct()
    {
        $this->main = new ScopeStack();
        $this->fibers = new \WeakMap();
        $this->errors = new \WeakMap();
    }

    private function stack(): ScopeStack
    {
        $fiber = \Fiber::getCurrent();

        return $fiber === null ? $this->main : $this->fibers[$fiber] ?? $this->main;
    }

    public function current(): ?UserScope
    {
        $users = $this->stack()->users;

        return $users === [] ? $this->requestUser : $users[count($users) - 1];
    }

    /** `null` outside any request, `withUser` and `withFields`. */
    public function context(): ?Context
    {
        $contexts = $this->stack()->contexts;

        return $contexts === [] ? $this->request : $contexts[count($contexts) - 1];
    }

    /**
     * Runs `$fn` as `$user` (`null` keeps the one around) and with more fields. An error that leaves it carries what was
     * around it: a framework's error handler runs outside.
     *
     * @template T
     * @param array<array-key, mixed> $fields
     * @param callable(): T $fn
     * @return T
     */
    public function run(?UserScope $user, array $fields, callable $fn): mixed
    {
        $fiber = \Fiber::getCurrent();
        if ($fiber !== null && !isset($this->fibers[$fiber])) {
            // the fiber starts from where the main code is: it was most likely created there
            $this->fibers[$fiber] = clone $this->main;
        }
        $stack = $this->stack();
        [$users, $contexts] = [$stack->users, $stack->contexts];
        $around = $this->context();
        if ($user !== null) {
            $stack->users[] = $user;
        }
        // a user outside any request (a job, a script) gets a context too, for the steps
        if ($around === null || $fields !== []) {
            $stack->contexts[] = $around === null ? new Context($fields) : $around->with($fields);
        }
        try {
            if ($user !== null) {
                Bridge::tell(static fn (TracingBridge $t) => $t->onUser($user->id));
            }

            return $fn();
        } catch (\Throwable $error) {
            $this->remember($error);

            throw $error;
        } finally {
            [$stack->users, $stack->contexts] = [$users, $contexts];
        }
    }

    private function remember(\Throwable $error): void
    {
        // the innermost one, the closest to where it happened, is the one that counts
        $this->errors[$error] ??= [
            'user' => $this->current(),
            'context' => $this->context(),
            'span' => Bridge::tell(static fn (TracingBridge $t) => $t->current()),
        ];
    }

    /**
     * What was around an error that left a `withUser` or a `withFields`.
     *
     * @return array{user: ?UserScope, context: ?Context, span: array{0: string, 1: string}|null}|null
     */
    public function around(mixed $error): ?array
    {
        return $error instanceof \Throwable ? $this->errors[$error] ?? null : null;
    }

    /** Changes the request's user; the same user again does not lose what is already known about them. */
    public function setRequest(string $id): void
    {
        if ($id === '') {
            $this->requestUser = null;
        } elseif ($this->requestUser?->id !== $id) {
            $this->requestUser = new UserScope($id);
        }
    }

    /** The request's route, known only after it started. */
    public function route(string $template): void
    {
        if ($this->request !== null) {
            $this->request->route = $template;
        }
        $context = $this->context();
        if ($context !== null) {
            $context->route = $template;
        }
    }

    /**
     * A request, a job or a message starts, from zero. With `$inside`, a job that runs in the middle of a request
     * (Laravel's `sync` queue): the request's scope waits for it.
     */
    public function beginWork(?string $device = null, ?int $inside = null, ?string $method = null): void
    {
        $aside = [$this->main, $this->requestUser, $this->request];
        $this->reset();
        $this->request = new Context(device: $device, method: $method);
        if ($inside !== null) {
            $this->aside[$inside] = $aside;
        } else {
            $this->aside = [];
        }
    }

    /** It ended: outside any work, or back to the request it ran inside of. */
    public function endWork(?int $inside = null): void
    {
        if ($inside === null) {
            $this->reset();
            $this->aside = [];
        } elseif (isset($this->aside[$inside])) {
            [$this->main, $this->requestUser, $this->request] = $this->aside[$inside];
            unset($this->aside[$inside]);
        }
    }

    private function reset(): void
    {
        $this->main = new ScopeStack();
        $this->requestUser = null;
        $this->request = null;
    }
}
