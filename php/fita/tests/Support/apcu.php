<?php

// The fake APCu, in the Store's namespace: the extension does not come with every PHP, and on the command line it is
// off. Whoever uses it passes `apcu: true` to the Store.
declare(strict_types=1);

namespace FitaSh\Internal;

final class FakeApcu
{
    /** @var array<string, array{0: mixed, 1: float}> */
    public static array $entries = [];
}

function apcu_fetch(string $key, ?bool &$ok = null): mixed
{
    $hit = FakeApcu::$entries[$key] ?? null;
    $ok = $hit !== null && $hit[1] > microtime(true);

    return $ok ? $hit[0] : false;
}

function apcu_store(string $key, mixed $value, int $ttl): bool
{
    FakeApcu::$entries[$key] = [$value, microtime(true) + $ttl];

    return true;
}

function apcu_add(string $key, mixed $value, int $ttl): bool
{
    apcu_fetch($key, $ok);

    return !$ok && apcu_store($key, $value, $ttl);
}

function apcu_delete(string $key): bool
{
    unset(FakeApcu::$entries[$key]);

    return true;
}
