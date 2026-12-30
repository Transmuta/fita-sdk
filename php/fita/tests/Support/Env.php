<?php

declare(strict_types=1);

namespace FitaSh\Tests\Support;

/** The process's FITA_* variables, cleared before and after each test. */
trait Env
{
    private const VARS = ['FITA_KEY', 'FITA_HOST', 'FITA_SERVICE', 'FITA_ENV', 'FITA_RELEASE', 'FITA_LOG_LEVEL', 'FITA_ENABLED', 'FITA_SAMPLE_RATE', 'FITA_REGION', 'FITA_METRICS', 'FITA_IGNORE_PATHS', 'FITA_TRACE_ROUTINE', 'FITA_IGNORE_STATIC_ASSETS', 'FITA_TRACE_PROPAGATION_TARGETS', 'OTEL_SERVICE_NAME'];

    private ?string $cacheDir = null;

    /** @var list<\FitaSh\Client> */
    private array $clients = [];

    protected function setUp(): void
    {
        foreach (self::VARS as $v) {
            putenv($v);
            unset($_ENV[$v], $_SERVER[$v]);
        }
        $this->cacheDir = sys_get_temp_dir() . '/fita-test-' . bin2hex(random_bytes(6));
    }

    protected function tearDown(): void
    {
        foreach (self::VARS as $v) {
            putenv($v);
        }
        if ($this->cacheDir !== null && is_dir($this->cacheDir)) {
            foreach ([...(glob($this->cacheDir . '/*') ?: []), ...(glob($this->cacheDir . '/.*') ?: [])] as $f) {
                if (is_file($f)) {
                    unlink($f);
                }
            }
            rmdir($this->cacheDir);
        }
        foreach ($this->clients as $client) {
            $client->close(0.1);
        }
        $this->clients = [];
    }
}
