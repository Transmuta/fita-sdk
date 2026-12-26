<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * "The job ran" (or failed), for the heartbeat with this slug in Monitors (`contract/heartbeats.json`). It goes as
 * Sentry's check-in, which Fita reads with the project's secret key, in the errors queue.
 *
 * @internal
 */
final class Heartbeat
{
    public const MAX_SLUG = 128;

    /**
     * The check-in, or `null` with a slug that will not do.
     *
     * @param float|null $duration in seconds
     * @return array<string, string|float>|null
     */
    public static function body(string $slug, string $status, ?float $duration, string $env, ?string $release): ?array
    {
        $slug = trim($slug);
        if ($slug === '' || strlen($slug) > self::MAX_SLUG) {
            return null;
        }
        $body = ['check_in_id' => Errors::eventId(), 'monitor_slug' => $slug, 'status' => $status === 'error' ? 'error' : 'ok', 'environment' => $env];
        if ($release !== null) {
            $body['release'] = $release;
        }
        if ($duration !== null && is_finite($duration) && $duration >= 0) {
            $body['duration'] = round($duration, 3);
        }

        return $body;
    }

    /** @param array<string, string|float> $body */
    public static function envelope(array $body, float $now): string
    {
        return Errors::json(['sent_at' => Clock::iso($now), 'sdk' => Settings::SDK]) . "\n" . '{"type":"check_in"}' . "\n" . Errors::json($body) . "\n";
    }
}
