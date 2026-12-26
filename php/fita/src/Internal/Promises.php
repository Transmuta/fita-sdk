<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * Work that goes on after the function returned: a promise (Guzzle's, or any other with `then`).
 *
 * @internal
 */
final class Promises
{
    /**
     * Calls `$done` or `$failed` when `$result` settles, or `$done` right away for what is not a promise. It listens on
     * the side: the promise the app gets is its own, the same one.
     *
     * @param \Closure(): void $done
     * @param \Closure(mixed): void $failed
     */
    public static function follow(mixed $result, \Closure $done, \Closure $failed): void
    {
        if (is_object($result) && method_exists($result, 'then')) {
            try {
                $result->then(static function () use ($done): void {
                    $done();
                }, static function (mixed $reason = null) use ($failed): void {
                    $failed($reason);
                });

                return;
            } catch (\Throwable) {
                // a `then` that is something else
            }
        }
        $done();
    }
}
