<?php

declare(strict_types=1);

namespace FitaSh\Tracing;

use OpenTelemetry\API\Trace\SpanKind;
use OpenTelemetry\API\Trace\StatusCode;
use OpenTelemetry\SDK\Trace\SpanDataInterface;

/**
 * A span in OTLP as JSON (`POST /v1/traces`): the ids in hexadecimal, the times in nanoseconds (text, because
 * they go over JSON's integer), the span kind in OTLP's numbering (OpenTelemetry PHP's is different: there the
 * client is 1 and the server, 2) and the attributes with the type of each value, already redacted by the main
 * package.
 *
 * @internal
 */
final class Otlp
{
    private const KINDS = [
        SpanKind::KIND_INTERNAL => 1,
        SpanKind::KIND_SERVER => 2,
        SpanKind::KIND_CLIENT => 3,
        SpanKind::KIND_PRODUCER => 4,
        SpanKind::KIND_CONSUMER => 5,
    ];

    private const STATUS = [StatusCode::STATUS_UNSET => 0, StatusCode::STATUS_OK => 1, StatusCode::STATUS_ERROR => 2];

    /** @return array<string, mixed>|null */
    public static function value(mixed $v): ?array
    {
        if (is_string($v)) {
            return ['stringValue' => $v];
        }
        if (is_bool($v)) {
            return ['boolValue' => $v];
        }
        if (is_int($v)) {
            return ['intValue' => (string) $v];
        }
        if (is_float($v) && is_finite($v)) {
            return ['doubleValue' => $v];
        }
        if (is_array($v) && array_is_list($v)) {
            return ['arrayValue' => ['values' => array_values(array_filter(array_map([self::class, 'value'], $v), static fn ($x): bool => $x !== null))]];
        }

        return null;
    }

    /**
     * @param iterable<string, mixed> $source
     * @param \Closure(array<string, mixed>): array<string, mixed> $clean
     * @return list<array{key: string, value: array<string, mixed>}>
     */
    public static function attributes(iterable $source, \Closure $clean): array
    {
        $raw = [];
        foreach ($source as $k => $v) {
            $raw[(string) $k] = $v;
        }
        $out = [];
        foreach ($clean($raw) as $key => $v) {
            $value = self::value($v);
            if ($value !== null) {
                $out[] = ['key' => (string) $key, 'value' => $value];
            }
        }

        return $out;
    }

    /**
     * A loose text with the same redaction: some instrumentations put the URL in the span's name.
     *
     * @param \Closure(array<string, mixed>): array<string, mixed> $clean
     */
    private static function text(string $value, \Closure $clean): string
    {
        return (string) ($clean(['m' => $value])['m'] ?? '');
    }

    /**
     * @param \Closure(array<string, mixed>): array<string, mixed> $clean
     * @return array<string, mixed>
     */
    public static function span(SpanDataInterface $s, \Closure $clean): array
    {
        $status = $s->getStatus();
        $events = [];
        foreach ($s->getEvents() as $e) {
            $events[] = [
                'timeUnixNano' => (string) $e->getEpochNanos(),
                'name' => self::text($e->getName(), $clean),
                'attributes' => self::attributes($e->getAttributes()->toArray(), $clean),
            ];
        }
        $out = [
            'traceId' => $s->getTraceId(),
            'spanId' => $s->getSpanId(),
            'name' => self::text($s->getName(), $clean),
            'kind' => self::KINDS[$s->getKind()] ?? 1,
            'startTimeUnixNano' => (string) $s->getStartEpochNanos(),
            'endTimeUnixNano' => (string) ($s->getEndEpochNanos() ?: $s->getStartEpochNanos()),
            'attributes' => self::attributes($s->getAttributes()->toArray(), $clean),
            'events' => $events,
            'status' => ['code' => self::STATUS[$status->getCode()] ?? 0],
        ];
        if ($status->getDescription() !== '') {
            $out['status']['message'] = self::text($status->getDescription(), $clean);
        }
        if ($s->getParentContext()->isValid()) {
            $out['parentSpanId'] = $s->getParentSpanId();
        }

        return $out;
    }

    /**
     * A `resourceSpans` with the spans, grouped by instrumentation scope.
     *
     * @param list<SpanDataInterface> $spans
     * @param array<string, mixed> $resource
     * @param \Closure(array<string, mixed>): array<string, mixed> $clean
     * @return array<string, mixed>
     */
    public static function resourceSpans(array $spans, array $resource, \Closure $clean): array
    {
        $scopes = [];
        foreach ($spans as $s) {
            $scope = $s->getInstrumentationScope();
            $name = $scope->getName();
            $version = $scope->getVersion();
            $key = $name . '@' . ($version ?? '');
            if (!isset($scopes[$key])) {
                $scopes[$key] = ['scope' => $version !== null && $version !== '' ? ['name' => $name, 'version' => $version] : ['name' => $name], 'spans' => []];
            }
            $scopes[$key]['spans'][] = self::span($s, $clean);
        }

        return ['resource' => ['attributes' => self::attributes($resource, $clean)], 'scopeSpans' => array_values($scopes)];
    }
}
