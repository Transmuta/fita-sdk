<?php

declare(strict_types=1);

namespace FitaSh\Tests\Support;

/**
 * The contract shared by all the SDKs (`contract/` at the root of the repository): the test reads the files, not a
 * copy. `FITA_CONTRACT_DIR` points to another directory (the mirror's CI, for example).
 */
trait Contract
{
    /** @return array<string, mixed> */
    private static function load(string $name): array
    {
        $dir = getenv('FITA_CONTRACT_DIR') ?: dirname(__DIR__, 4) . '/contract';
        $raw = file_get_contents($dir . '/' . $name);
        self::assertIsString($raw, 'could not find ' . $dir . '/' . $name);

        return json_decode($raw, true, 512, JSON_THROW_ON_ERROR);
    }

    /**
     * The contract's list with each expression as PHP writes it.
     *
     * @param list<mixed> $list
     * @return list<mixed>
     */
    private static function patterns(array $list): array
    {
        return array_map(static fn ($p) => is_array($p) ? ['regex' => '/' . str_replace('/', '\/', $p['regex']) . '/'] : $p, $list);
    }
}
