<?php

declare(strict_types=1);

namespace FitaSh\Tests\Support;

use FitaSh\Client;

/** A client with the fake Fita, the test's clock and the warnings kept. */
trait FakeClient
{
    use Env;

    private FakeHttp $http;
    private float $clock = 1_800_000_000.0;

    /** @var list<string> */
    private array $warnings = [];

    /** @var list<float> */
    private array $slept = [];

    /** @param array<string, mixed> $options */
    private function client(array $options = [], string $mode = 'cli'): Client
    {
        $this->http ??= new FakeHttp();
        $client = new Client([
            'http' => $this->http,
            'writer' => function (string $line): void {
                $this->warnings[] = $line;
            },
            'now' => fn (): float => $this->clock,
            'sleep' => function (float $s): void {
                $this->slept[] = $s;
                $this->clock += $s;
            },
            'mode' => $mode,
        ]);
        $client->init($options + [
            'key' => 'fita_br_sec_test1234567890', 'host' => 'http://127.0.0.1:9', 'service' => 'shop', 'release' => 'abc123', 'cache_dir' => $this->cacheDir,
            'php_errors' => false, 'capture_uncaught' => false, 'flush_on_exit' => false,
        ]);
        $this->clients[] = $client;

        return $client;
    }

    private function warned(string $text): bool
    {
        return str_contains(implode("\n", $this->warnings), $text);
    }
}
