<?php

declare(strict_types=1);

namespace FitaSh\Tests\Support;

/** Reads the points that arrived at `/v1/metrics`, without the OTLP nesting. */
final class Points
{
    /** @param list<array{key: string, value: array{stringValue: string}}> $list */
    private static function attributes(array $list): array
    {
        $out = [];
        foreach ($list as $a) {
            $out[$a['key']] = $a['value']['stringValue'];
        }

        return $out;
    }

    /**
     * @param list<string> $bodies
     * @return list<array<string, mixed>>
     */
    public static function of(array $bodies, ?string $name = null): array
    {
        $out = [];
        foreach ($bodies as $body) {
            foreach (json_decode($body, true, 512, JSON_THROW_ON_ERROR)['resourceMetrics'] as $rm) {
                foreach ($rm['scopeMetrics'] as $sm) {
                    foreach ($sm['metrics'] as $m) {
                        $kind = array_values(array_intersect(['gauge', 'sum', 'histogram'], array_keys($m)))[0];
                        foreach ($m[$kind]['dataPoints'] as $p) {
                            if ($name === null || $m['name'] === $name) {
                                $out[] = [
                                    'name' => $m['name'], 'kind' => $kind, 'unit' => $m['unit'] ?? '', 'scope' => $sm['scope'],
                                    'labels' => self::attributes($p['attributes']), 'resource' => self::attributes($rm['resource']['attributes']),
                                ] + $p + $m[$kind];
                            }
                        }
                    }
                }
            }
        }

        return $out;
    }

    /**
     * The name of each point's metric and its label keys and values, as text: where an id would leak. The rest of the
     * body is numbers, and the digits of a duration or of a time can match a short id by chance.
     *
     * @param list<string> $bodies
     */
    public static function labels(array $bodies): string
    {
        return json_encode(
            array_map(static fn (array $p): array => [$p['name'], $p['labels']], self::of($bodies)),
            JSON_THROW_ON_ERROR | JSON_UNESCAPED_SLASHES,
        );
    }

    /**
     * The measured requests: `"GET /orders/{id} 200" => how many`.
     *
     * @param list<string> $bodies
     * @return array<string, int>
     */
    public static function requests(array $bodies): array
    {
        $out = [];
        foreach (self::of($bodies, 'http.server.request.duration') as $p) {
            $key = $p['labels']['http.request.method'] . ' ' . ($p['labels']['http.route'] ?? '-') . ' ' . ($p['labels']['http.response.status_code'] ?? '-');
            $out[$key] = ($out[$key] ?? 0) + $p['count'];
        }
        ksort($out);

        return $out;
    }
}
