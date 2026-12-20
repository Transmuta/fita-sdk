<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The metrics accumulator (`contract/metrics.json`): what `Fita::metric` and the request duration add up, so
 * that one point is sent per series per minute, not one per call.
 *
 * **The sum is sent as a delta** (what happened in the period), not as the total: the totals of several
 * processes would fight over the same series.
 *
 * **The series cap** holds for 24 h: a label that changes on every request (the order id) would create one
 * series per call, which weighs on Fita and on the bill. Past the cap, the count is added to a single series,
 * with `otel.metric.overflow`, and the SDK warns which metric it is.
 *
 * A call has two halves: `call` redacts and cuts (in the middle of the request, with no lock at all), and
 * `add` adds it up. In a long-running process, both run together; on the web, the first runs in each request,
 * and the second in whoever closes the period (`MetricsFile`).
 *
 * @internal
 *
 * @phpstan-type Call array{0: string, 1: list<array{0: string, 1: string}>, 2: float, 3: ?string, 4: ?string}
 * @phpstan-type Point array{name: string, type: string, unit: string, labels: list<array{0: string, 1: string}>, value: float, count: int, counts: list<int>, bounds: list<int|float>}
 */
final class Metrics
{
    public const INTERVAL = 60.0;
    public const TYPES = ['gauge', 'counter', 'histogram'];
    public const LIMITS = [
        'names' => 1000, 'series_per_metric' => 500, 'series' => 2000, 'forget_hours' => 24, 'labels' => 20,
        'name_length' => 200, 'label_name_length' => 100, 'label_value_length' => 200,
    ];

    /** The buckets, by unit: the same in every language, because Fita adds the series up bucket by bucket. */
    public const BOUNDS = [
        's' => [0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1, 2.5, 5, 7.5, 10],
        'By' => [1024, 4096, 16384, 65536, 262144, 1048576, 4194304, 16777216, 67108864, 268435456, 1073741824],
        'default' => [0, 5, 10, 25, 50, 75, 100, 250, 500, 750, 1000, 2500, 5000, 7500, 10000],
    ];

    private const OVERFLOW = [['otel.metric.overflow', 'true']];
    private const METHODS = ['GET', 'HEAD', 'POST', 'PUT', 'DELETE', 'CONNECT', 'OPTIONS', 'TRACE', 'PATCH'];
    private const SERVERLESS = ['AWS_LAMBDA_FUNCTION_NAME', 'VERCEL', 'K_SERVICE', 'FUNCTIONS_WORKER_RUNTIME', 'NETLIFY'];

    /** @var array<string, int|float> */
    private array $limits;

    /** @var array<string, array{type: string, unit: string, series: array<string, true>}> */
    private array $metrics = [];
    private int $known = 0;
    private float $knownSince;

    /** @var array<string, array{name: string, labels: list<array{0: string, 1: string}>, value: float, count: int, counts: list<int>, scale: string}> `scale` is the unit of the buckets */
    private array $current = [];

    /**
     * @param \Closure(string, string): void $warn
     * @param array<string, int|float> $limits
     */
    public function __construct(private readonly \Closure $warn, float $now, array $limits = [])
    {
        $this->limits = $limits + self::LIMITS;
        $this->knownSince = $now;
    }

    /**
     * What is on (`all`, `app` or `off`): `FITA_METRICS` wins over the option, and the public key does not send
     * metrics.
     *
     * @param \Closure(string): void $warn
     */
    public static function mode(mixed $option, ?string $env, bool $publicKey, \Closure $warn): string
    {
        if ($publicKey) {
            return 'off';
        }
        foreach ([$env, $option] as $value) {
            if ($value === null || $value === '') {
                continue;
            }
            $text = is_bool($value) ? ($value ? 'all' : 'off') : (is_string($value) ? strtolower(trim($value)) : '');
            $mode = ['all' => 'all', 'true' => 'all', 'off' => 'off', 'false' => 'off', 'app' => 'app'][$text] ?? null;
            if ($mode !== null) {
                return $mode;
            }
            $warn('metrics ' . var_export(is_scalar($value) ? $value : gettype($value), true) . ' does not exist: use all, app (only the ones from Fita::metric) or off.');
        }

        return 'all';
    }

    /**
     * The labels of `http.server.request.duration`: the route is the template; without it, the URL is not sent.
     *
     * @return array<string, string>
     */
    public static function requestLabels(mixed $method, mixed $route, mixed $status): array
    {
        $verb = is_string($method) ? strtoupper($method) : '';
        $labels = ['http.request.method' => in_array($verb, self::METHODS, true) ? $verb : '_OTHER'];
        if (is_string($route) && $route !== '') {
            $labels['http.route'] = $route;
        }
        if (is_int($status)) {
            $labels['http.response.status_code'] = (string) $status;
        }

        return $labels;
    }

    /** In a serverless function, each instance has its own machine name, and each one would be a series. */
    public static function serverless(): bool
    {
        foreach (self::SERVERLESS as $name) {
            if (trim((string) getenv($name)) !== '') {
                return true;
            }
        }

        return false;
    }

    /**
     * The call redacted and cut, ready to add up, or `null` if it is not valid.
     *
     * @param \Closure(string, string): void $warn
     * @return Call|null
     */
    public static function call(Redact $policy, \Closure $warn, mixed $name, mixed $value, mixed $labels = null, mixed $type = null, mixed $unit = null): ?array
    {
        if (!is_string($name) || trim($name) === '') {
            return null;
        }
        if ((!is_int($value) && !is_float($value)) || !is_finite((float) $value)) {
            $warn('metric:value', 'the metric "' . Text::cut($name, 60) . '" came without a number, and was not sent.');

            return null;
        }
        $pairs = [];
        if (is_array($labels) && $labels !== []) {
            // lists and objects are not labels, not even redacted
            $given = [];
            foreach ($labels as $k => $v) {
                if (is_scalar($v)) {
                    // the number becomes text before the redaction: a CPF as a number is hidden like a written one
                    $given[$k] = is_bool($v) ? ($v ? 'true' : 'false') : Text::of($v);
                }
            }
            foreach ((array) $policy->cleanFields($given) as $k => $v) {
                $k = Text::cut((string) $k, self::LIMITS['label_name_length']);
                if ($k !== '') {
                    $pairs[$k] = [$k, Text::cut((string) $v, self::LIMITS['label_value_length'])];
                }
            }
            usort($pairs, static fn (array $a, array $b): int => strcmp($a[0], $b[0]));
            $pairs = array_slice($pairs, 0, self::LIMITS['labels']);
        }

        return [
            Text::cut($policy->text(trim($name)), self::LIMITS['name_length']),
            $pairs,
            (float) $value,
            is_string($type) && in_array($type, self::TYPES, true) ? $type : null,
            is_string($unit) && $unit !== '' ? Text::cut($unit, 63) : null,
        ];
    }

    /**
     * Adds up a call that is already redacted.
     *
     * @param Call $call
     */
    public function add(array $call): void
    {
        [$name, $labels, $value, $type, $unit] = $call;
        if (!isset($this->metrics[$name])) {
            if (count($this->metrics) >= $this->limits['names']) {
                ($this->warn)('metric:names', 'more than ' . $this->limits['names'] . ' metric names: "' . Text::cut($name, 60) . '" was not sent. Whatever changes on every call cannot go in the name.');

                return;
            }
            $this->metrics[$name] = ['type' => $type ?? 'gauge', 'unit' => '', 'series' => []];
        }
        $metric = &$this->metrics[$name];
        $kind = $metric['type'];
        $key = self::key($name, $labels);
        if ($labels !== []) {
            $short = self::short($key);
            if (!isset($metric['series'][$short])) {
                if (count($metric['series']) >= $this->limits['series_per_metric'] || $this->known >= $this->limits['series']) {
                    ($this->warn)(
                        'metric:series:' . $name,
                        'the metric "' . $name . '" went over the cap of label combinations: ' . ($kind === 'gauge' ? 'new ones are not sent' : 'new ones are added up in a single series') . '. Remove the label that changes on every request.',
                    );
                    if ($kind === 'gauge') {
                        return;
                    }
                    $labels = self::OVERFLOW;
                    $key = self::key($name, $labels);
                } else {
                    $metric['series'][$short] = true;
                    $this->known++;
                }
            }
        }
        if ($type !== null && $type !== $kind) {
            ($this->warn)('metric:type:' . $name, 'the metric "' . $name . '" is a ' . $kind . ', and a call asked for ' . $type . ': it stays a ' . $kind . '.');
        }
        if ($metric['unit'] === '' && $unit !== null) {
            $metric['unit'] = $unit;
        }
        if ($kind !== 'gauge' && $value < 0) {
            ($this->warn)('metric:negative:' . $name, 'the metric "' . $name . '" (' . $kind . ') does not accept a negative value: the call was not sent.');

            return;
        }
        $this->current[$key] ??= ['name' => $name, 'labels' => $labels, 'value' => 0.0, 'count' => 0, 'counts' => [], 'scale' => ''];
        $point = &$this->current[$key];
        if ($kind === 'gauge') {
            $point['value'] = $value;

            return;
        }
        $point['value'] += $value;
        if ($kind === 'histogram') {
            if ($point['count'] === 0) {
                // a unit that only arrives later does not change the buckets of what was already counted
                $point['scale'] = isset(self::BOUNDS[$metric['unit']]) ? $metric['unit'] : 'default';
                $point['counts'] = array_fill(0, count(self::BOUNDS[$point['scale']]) + 1, 0);
            }
            $point['counts'][self::bucket($value, self::BOUNDS[$point['scale']])]++;
            $point['count']++;
        }
    }

    /**
     * The value's bucket. The upper bound is included in it, as in OpenTelemetry.
     *
     * @param list<int|float> $bounds
     */
    private static function bucket(float $value, array $bounds): int
    {
        $i = 0;
        while ($i < count($bounds) && $value > $bounds[$i]) {
            $i++;
        }

        return $i;
    }

    /**
     * The points of the period, one per series, and the period starts over.
     *
     * @return list<Point>
     */
    public function drain(float $now): array
    {
        $points = [];
        foreach ($this->current as $point) {
            // a sum that overflowed the number is not a point: in the JSON, it would bring down the whole request
            if (is_finite($point['value'])) {
                ['type' => $type, 'unit' => $unit] = $this->metrics[$point['name']];
                $bounds = $type === 'histogram' ? self::BOUNDS[$point['scale']] : [];
                unset($point['scale']);
                $points[] = ['type' => $type, 'unit' => $unit, 'bounds' => $bounds] + $point;
            }
        }
        $this->current = [];
        if ($now - $this->knownSince >= $this->limits['forget_hours'] * 3600) {
            $this->knownSince = $now;
            $this->known = 0;
            foreach ($this->metrics as &$metric) {
                $metric['series'] = [];
            }
        }

        return $points;
    }

    /**
     * What survives from one period to the next (the type, the unit and the known series of each metric) and the
     * open totals, to store on disk.
     *
     * @return array<string, mixed>
     */
    public function export(): array
    {
        $metrics = [];
        foreach ($this->metrics as $name => $m) {
            // pairs, not a map: a name like "404" would become a number as an array key
            $metrics[] = [(string) $name, $m['type'], $m['unit'], array_map('strval', array_keys($m['series']))];
        }

        return ['since' => $this->knownSince, 'metrics' => $metrics, 'current' => array_values($this->current)];
    }

    /** Goes back to what `export` stored. Whatever does not have the right shape is left out. */
    public function import(mixed $state): void
    {
        if (!is_array($state) || !is_numeric($state['since'] ?? null) || !is_array($state['metrics'] ?? null)) {
            return;
        }
        $this->knownSince = (float) $state['since'];
        foreach ($state['metrics'] as $m) {
            if (is_array($m) && is_string($m[0] ?? null) && in_array($m[1] ?? null, self::TYPES, true) && is_string($m[2] ?? null) && is_array($m[3] ?? null)) {
                $series = array_fill_keys(array_filter($m[3], 'is_string'), true);
                $this->metrics[$m[0]] = ['type' => $m[1], 'unit' => $m[2], 'series' => $series];
                $this->known += count($series);
            }
        }
        foreach (is_array($state['current'] ?? null) ? $state['current'] : [] as $p) {
            $name = is_array($p) ? ($p['name'] ?? null) : null;
            if (!is_string($name) || !isset($this->metrics[$name]) || !is_numeric($p['value'] ?? null) || !is_int($p['count'] ?? null)) {
                continue;
            }
            $labels = self::pairs($p['labels'] ?? null);
            $counts = is_array($p['counts'] ?? null) ? array_values(array_filter($p['counts'], 'is_int')) : [];
            $scale = is_string($p['scale'] ?? null) ? $p['scale'] : '';
            if ($labels === null || ($this->metrics[$name]['type'] === 'histogram' && count($counts) !== count(self::BOUNDS[$scale] ?? []) + 1)) {
                continue;
            }
            $this->current[self::key($name, $labels)] = ['scale' => $scale, 'name' => $name, 'labels' => $labels, 'value' => (float) $p['value'], 'count' => $p['count'], 'counts' => $counts];
        }
    }

    /**
     * A call read from disk, if it has the shape of one.
     *
     * @return Call|null
     */
    public static function restore(mixed $call): ?array
    {
        if (!is_array($call) || !is_string($call[0] ?? null) || (!is_int($call[2] ?? null) && !is_float($call[2] ?? null))) {
            return null;
        }
        $labels = self::pairs($call[1] ?? null);
        $type = $call[3] ?? null;
        $unit = $call[4] ?? null;
        if ($labels === null || ($type !== null && !in_array($type, self::TYPES, true)) || ($unit !== null && !is_string($unit))) {
            return null;
        }

        return [$call[0], $labels, (float) $call[2], $type, $unit];
    }

    /** @return list<array{0: string, 1: string}>|null */
    private static function pairs(mixed $labels): ?array
    {
        if (!is_array($labels)) {
            return null;
        }
        $out = [];
        foreach ($labels as $pair) {
            if (!is_array($pair) || !is_string($pair[0] ?? null) || !is_string($pair[1] ?? null)) {
                return null;
            }
            $out[] = [$pair[0], $pair[1]];
        }

        return $out;
    }

    /** @param list<array{0: string, 1: string}> $labels */
    private static function key(string $name, array $labels): string
    {
        $key = $name;
        foreach ($labels as [$k, $v]) {
            $key .= "\0" . $k . "\0" . $v;
        }

        return $key;
    }

    /** The known series, in short form: up to 2,000 of them live in the period's file. */
    private static function short(string $key): string
    {
        return substr(base64_encode(hash('sha256', $key, true)), 0, 12);
    }

    /**
     * A queue item: an OTLP `resourceMetrics` in JSON, with the sum as a delta.
     *
     * @param list<Point> $points
     * @param array<string, string> $resource
     * @param array<string, string> $sdk
     */
    public static function payload(array $points, float $start, float $end, array $resource, array $sdk): string
    {
        $period = ['startTimeUnixNano' => self::nanos($start), 'timeUnixNano' => self::nanos(max($start, $end))];
        $byName = [];
        foreach ($points as $point) {
            $byName["\0" . $point['name']][] = $point;
        }
        $metrics = [];
        foreach ($byName as $group) {
            $first = $group[0];
            $entry = ['name' => $first['name']] + ($first['unit'] !== '' ? ['unit' => $first['unit']] : []);
            $data = [];
            foreach ($group as $p) {
                $base = ['attributes' => self::attributes($p['labels'])];
                $data[] = match ($first['type']) {
                    'histogram' => $base + $period + ['count' => $p['count'], 'sum' => $p['value'], 'bucketCounts' => $p['counts'], 'explicitBounds' => $p['bounds']],
                    'counter' => $base + $period + ['asDouble' => $p['value']],
                    default => $base + ['timeUnixNano' => $period['timeUnixNano'], 'asDouble' => $p['value']],
                };
            }
            $metrics[] = $entry + match ($first['type']) {
                'histogram' => ['histogram' => ['aggregationTemporality' => 1, 'dataPoints' => $data]],
                'counter' => ['sum' => ['aggregationTemporality' => 1, 'isMonotonic' => true, 'dataPoints' => $data]],
                default => ['gauge' => ['dataPoints' => $data]],
            };
        }
        $about = [];
        foreach ($resource as $k => $v) {
            $about[] = [$k, $v];
        }

        return Errors::json([
            'resource' => ['attributes' => self::attributes($about)],
            'scopeMetrics' => [['scope' => $sdk, 'metrics' => $metrics]],
        ]);
    }

    /**
     * @param list<array{0: string, 1: string}> $pairs
     * @return list<array<string, mixed>>
     */
    private static function attributes(array $pairs): array
    {
        return array_map(static fn (array $p): array => ['key' => $p[0], 'value' => ['stringValue' => $p[1]]], $pairs);
    }

    private static function nanos(float $seconds): string
    {
        return sprintf('%d%06d000', (int) floor($seconds), (int) (($seconds - floor($seconds)) * 1e6));
    }
}
