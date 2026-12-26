<?php

declare(strict_types=1);

namespace FitaSh\Tracing;

/**
 * The targets that receive the `traceparent` in outgoing calls (`trace_propagation_targets`). Outside them, the
 * call becomes a span all the same, but goes out without the header: the trace id does not leak to another
 * company's service.
 *
 * Each target is an exact host (`api.example.com`, case-insensitive, with any port, or `api.example.com:8080` with
 * only that one), the subdomains of one (`*.example.com`), `*` (every address), the beginning of a URL (`https://api.example.com/v2`, which matches `/v2/orders`, but not `/v2x` or
 * `api.example.com.other.site`) or a PCRE regular expression over the whole URL
 * (`['regex' => '#^https://[a-z]+\.internal/#']`). The rules are in `contract/targets.json`.
 *
 * @internal
 */
final class Targets
{
    /**
     * The valid targets in the option; the rest is left out, with a warning.
     *
     * @return list<string|array{regex: string}>
     */
    public static function parse(mixed $option): array
    {
        if (is_string($option)) {
            $option = array_filter(array_map('trim', explode(',', $option)));
        }
        $option ??= [];
        if (!is_array($option)) {
            // the warning below
            $option = [$option];
        }
        $out = [];
        foreach ($option as $target) {
            if (is_string($target) && trim($target) !== '') {
                $out[] = strtolower(trim($target));
            } elseif (is_array($target) && is_string($target['regex'] ?? null) && @preg_match($target['regex'], '') !== false) {
                $out[] = ['regex' => $target['regex']];
            } else {
                error_log('[fita] traceparent target ignored (trace_propagation_targets): use a host, *.domain, the beginning of a URL or [\'regex\' => ...].');
            }
        }

        return $out;
    }

    /** @param list<string|array{regex: string}> $targets */
    public static function match(array $targets, string $url): bool
    {
        if ($targets === []) {
            return false;
        }
        $parts = parse_url($url);
        if (!is_array($parts) || !isset($parts['scheme'], $parts['host'])) {
            // not a URL: nobody to trust
            return false;
        }
        $host = strtolower(trim($parts['host'], '[]'));
        $port = $parts['port'] ?? ['http' => 80, 'https' => 443][strtolower($parts['scheme'])] ?? null;
        $lower = strtolower($url);
        foreach ($targets as $target) {
            if (is_array($target)) {
                if (@preg_match($target['regex'], $url) === 1) {
                    return true;
                }
                continue;
            }
            if (str_contains($target, '://')) {
                if (str_starts_with($lower, $target)) {
                    $next = substr($lower, strlen($target), 1);
                    if ($next === '' || str_ends_with($target, '/') || in_array($next, ['/', '?', '#'], true)) {
                        return true;
                    }
                }
                continue;
            }
            if ($target === '*') {
                return true;
            }
            if (str_starts_with($target, '*.')) {
                $suffix = substr($target, 1);
                if (str_ends_with($host, $suffix) && strlen($host) > strlen($suffix)) {
                    return true;
                }
            } elseif ($host === $target || $host . ':' . $port === $target) {
                return true;
            }
        }

        return false;
    }
}
