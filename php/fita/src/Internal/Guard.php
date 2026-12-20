<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * What guarantees that the SDK never takes the app down: every public call runs in here, and an internal
 * error becomes a warning.
 *
 * It also keeps the SDK from calling itself. `before_send`, a `__toString` or the app's error handler can call
 * Fita in the middle of one of its calls: that second call answers with the `$fallback`, or one log would
 * generate another forever.
 *
 * @internal
 */
final class Guard
{
    private bool $inside = false;

    /** @var (\Closure(): void)|null what arrived in the middle of a call and waits for it to finish */
    private ?\Closure $later = null;

    public function __construct(private readonly Alerts $alerts)
    {
    }

    /** Is an SDK call in progress? */
    public function inside(): bool
    {
        return $this->inside;
    }

    /**
     * Runs `$fn` and returns what it returns, or the `$fallback` if it throws.
     *
     * @template T
     * @param T $fallback
     * @param \Closure(): T $fn
     * @return T
     */
    public function run(string $name, mixed $fallback, #[\SensitiveParameter] \Closure $fn): mixed
    {
        if ($this->inside) {
            return $fallback;
        }
        $this->inside = true;
        try {
            return $fn();
        } catch (\Throwable $error) {
            $this->alerts->alert('internal:' . $name, 'internal error in ' . $name . ', the app carries on: ' . $error->getMessage());

            return $fallback;
        } finally {
            $this->inside = false;
            if ($this->later !== null) {
                $later = $this->later;
                $this->later = null;
                $later();
            }
        }
    }

    /**
     * Runs `$fn` now, or as soon as the call in progress finishes: a signal arrives at any moment, and in the
     * middle of a send the queue is half done.
     *
     * @param \Closure(): void $fn
     */
    public function soon(\Closure $fn): void
    {
        if ($this->inside) {
            $this->later = $fn;

            return;
        }
        $fn();
    }

    /**
     * Runs `$fn` without letting the SDK call itself, but without swallowing its error.
     *
     * @param \Closure(): void $fn
     */
    public function hold(\Closure $fn): void
    {
        $this->inside = true;
        try {
            $fn();
        } finally {
            $this->inside = false;
        }
    }
}
