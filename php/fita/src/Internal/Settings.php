<?php

declare(strict_types=1);

namespace FitaSh\Internal;

use FitaSh\Client;

/**
 * The configuration already checked, which does not change after `init`. `SettingsReader` builds it.
 *
 * @internal
 *
 * @phpstan-type Batch array{interval: float, max_items: int, max_bytes: int}
 */
final class Settings
{
    /** The log levels, from least to most important. */
    public const LEVELS = ['debug' => 0, 'info' => 1, 'warn' => 2, 'error' => 3];

    /** Who sent it, in the error's envelope and in the metrics. */
    public const SDK = ['name' => 'fita-sh.php', 'version' => Client::VERSION];

    /**
     * @param \SensitiveParameterValue $key the key: this way it does not show up in a `var_dump` of the client
     * @param int $minLevel the minimum log level, in `LEVELS`
     * @param float|null $sampleRate the fraction of traces, or `null` (the tracing package's is used)
     * @param bool $dryRun in `development`, writes what it would send, and does not send it
     * @param (\Closure(array<string, mixed>): mixed)|null $beforeSend
     * @param float $flagsInterval how often the flag rules are refreshed, in seconds
     * @param bool $finishRequest delivers the response before sending, at the end of the request
     * @param int $bufferBytes the cap of the logs queue (the others get a quarter of it)
     * @param Batch $batch
     * @param string $metrics `all`, `app` or `off`
     * @param array{max: int, period: float} $burst the burst cap on logs; `max` 0 turns it off
     * @param bool $breadcrumbs the request's last steps go with its error
     * @param bool $fullPaths the address of an outgoing call keeps its whole path
     * @param list<string> $keepProperties the user's properties that `identify` also sends
     * @param Routine $routine the requests that become neither a trace nor a metric
     * @param mixed $propagationTargets who gets the `traceparent`, as the app wrote it: the tracing package reads it
     */
    public function __construct(
        public readonly \SensitiveParameterValue $key,
        public readonly Store $store,
        public readonly string $host,
        public readonly string $service,
        public readonly string $env,
        public readonly ?string $release,
        public readonly int $minLevel,
        public readonly ?float $sampleRate,
        public readonly bool $dryRun,
        public readonly ?\Closure $beforeSend,
        public readonly Redact $policy,
        public readonly float $flagsInterval,
        public readonly string $serverName,
        public readonly bool $finishRequest,
        public readonly bool $phpErrors,
        public readonly bool $captureUncaught,
        public readonly bool $flushOnExit,
        public readonly int $bufferBytes,
        public readonly array $batch,
        public readonly string $metrics,
        public readonly array $burst,
        public readonly IgnoreErrors $ignoreErrors,
        public readonly bool $breadcrumbs,
        public readonly bool $fullPaths,
        public readonly array $keepProperties,
        public readonly Routine $routine,
        public readonly mixed $propagationTargets,
    ) {
    }
}
