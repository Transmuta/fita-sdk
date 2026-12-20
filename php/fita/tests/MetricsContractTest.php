<?php

declare(strict_types=1);

namespace FitaSh\Tests;

use FitaSh\Internal\Errors;
use FitaSh\Internal\Metrics;
use FitaSh\Internal\Redact;
use FitaSh\Internal\Text;
use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;

/**
 * The metrics contract (`contract/metrics.json`) and the text one (`contract/text.json`), read from the file, case by
 * case.
 */
final class MetricsContractTest extends TestCase
{
    /** @return array<string, mixed> */
    private static function load(string $name): array
    {
        $dir = getenv('FITA_CONTRACT_DIR') ?: dirname(__DIR__, 3) . '/contract';

        return json_decode((string) file_get_contents($dir . '/' . $name), true, 512, JSON_THROW_ON_ERROR);
    }

    /** @return iterable<string, array{array<string, mixed>}> */
    private static function cases(string $file, string $section): iterable
    {
        foreach (self::load($file)[$section] as $i => $case) {
            yield sprintf('%02d %s', $i, $case['name'] ?? json_encode($case, JSON_UNESCAPED_UNICODE)) => [$case];
        }
    }

    public function testTheIntervalTheLimitsAndTheBounds(): void
    {
        $c = self::load('metrics.json');
        self::assertEquals($c['interval_seconds'], Metrics::INTERVAL);
        self::assertSame($c['limits'], Metrics::LIMITS);
        self::assertSame($c['bounds'], Metrics::BOUNDS);
    }

    /** @return iterable<string, array{array<string, mixed>}> */
    public static function modeCases(): iterable
    {
        return self::cases('metrics.json', 'mode');
    }

    /** @param array<string, mixed> $c */
    #[DataProvider('modeCases')]
    public function testWhatTurnsOn(array $c): void
    {
        self::assertSame($c['expected'], Metrics::mode($c['option'] ?? null, $c['env'] ?? null, $c['public_key'] ?? false, static function (): void {}));
    }

    /**
     * @param list<array<string, mixed>> $points
     * @return list<array<string, mixed>>
     */
    private static function shape(array $points): array
    {
        $bounds = self::load('metrics.json')['bounds'];
        $out = [];
        foreach ($points as $p) {
            $shape = ['name' => $p['name'], 'type' => $p['type'], 'unit' => $p['unit'], 'labels' => array_column($p['labels'], 1, 0)];
            if ($p['type'] === 'histogram') {
                self::assertSame($bounds[$p['unit']] ?? $bounds['default'], $p['bounds']);
                self::assertCount(count($p['bounds']) + 1, $p['counts']);
                $shape += ['count' => $p['count'], 'sum' => $p['value'], 'buckets' => array_filter($p['counts'])];
            } else {
                $shape += ['value' => $p['value']];
            }
            $out[] = $shape;
        }

        return self::ordered($out);
    }

    /**
     * @param list<array<string, mixed>> $points
     * @return list<array<string, mixed>>
     */
    private static function ordered(array $points): array
    {
        foreach ($points as &$p) {
            ksort($p['labels']);
        }
        unset($p);
        usort($points, static fn (array $a, array $b): int => json_encode([$a['name'], $a['labels']]) <=> json_encode([$b['name'], $b['labels']]));

        return $points;
    }

    /** @return iterable<string, array{array<string, mixed>}> */
    public static function aggregateCases(): iterable
    {
        return self::cases('metrics.json', 'aggregate');
    }

    /** @param array<string, mixed> $c */
    #[DataProvider('aggregateCases')]
    public function testAggregateInOneProcess(array $c): void
    {
        $this->check($c, static fn (Metrics $m): Metrics => $m);
    }

    /**
     * The same, with everything going to disk and back on each call, as on PHP-FPM.
     *
     * @param array<string, mixed> $c
     */
    #[DataProvider('aggregateCases')]
    public function testAggregateAcrossRequests(array $c): void
    {
        $this->check($c, static function (Metrics $m) use ($c): Metrics {
            $fresh = new Metrics(static function (): void {}, 0.0, $c['limits'] ?? []);
            $fresh->import(json_decode(Errors::json($m->export()), true));

            return $fresh;
        });
    }

    /**
     * @param array<string, mixed> $c
     * @param \Closure(Metrics): Metrics $between
     */
    private function check(array $c, \Closure $between): void
    {
        $quiet = static function (): void {};
        $policy = new Redact();
        $metrics = new Metrics($quiet, 0.0, $c['limits'] ?? []);
        $sent = [];
        foreach ($c['calls'] as $call) {
            if (isset($call['send'])) {
                $sent[] = self::shape($metrics->drain(1.0));
            } else {
                $clean = Metrics::call($policy, $quiet, $call['name'], $call['value'], $call['labels'] ?? null, $call['type'] ?? null, $call['unit'] ?? null);
                if ($clean !== null) {
                    $metrics->add(Metrics::restore(json_decode(Errors::json($clean), true)) ?? self::fail('the call did not come back from disk'));
                }
            }
            $metrics = $between($metrics);
        }
        if (count($sent) < count($c['expected'])) {
            $sent[] = self::shape($metrics->drain(1.0));
        }
        self::assertEquals(array_map(self::ordered(...), $c['expected']), $sent);
    }

    /** @return iterable<string, array{array<string, mixed>}> */
    public static function requestCases(): iterable
    {
        return self::cases('metrics.json', 'requests');
    }

    /** @param array<string, mixed> $c */
    #[DataProvider('requestCases')]
    public function testRequestLabels(array $c): void
    {
        $r = $c['request'];
        self::assertEquals($c['expected'], Metrics::requestLabels($r['method'] ?? null, $r['route'] ?? null, $r['status'] ?? null));
    }

    // ----- the text -----

    /** @return iterable<string, array{array<string, mixed>}> */
    public static function cutCases(): iterable
    {
        foreach (self::cases('text.json', 'cut') as $name => [$case]) {
            if ($case['units'] === 'bytes') {
                yield $name => [$case];
            }
        }
    }

    /** @param array<string, mixed> $c */
    #[DataProvider('cutCases')]
    public function testTheCutNeverLeavesHalfACharacter(array $c): void
    {
        self::assertSame($c['expected'], Text::cut($c['text'], $c['max']));
    }

    /** @return iterable<string, array{array<string, mixed>}> */
    public static function brokenCases(): iterable
    {
        foreach (self::cases('text.json', 'broken') as $name => [$case]) {
            if (isset($case['utf8'])) {
                yield $name => [$case];
            }
        }
    }

    /** @param array<string, mixed> $c */
    #[DataProvider('brokenCases')]
    public function testTheTextTheAppSentBrokenIsFixed(array $c): void
    {
        $text = implode('', array_map('chr', $c['utf8']));
        $expected = ['message' => $c['expected'], 'fields' => [$c['expected'] => [$c['expected']]]];
        $clean = (new Redact())->cleanItem('log', ['message' => $text, 'fields' => [$text => [$text]]]);
        self::assertSame($expected, json_decode(Errors::json($clean), true, 512, JSON_THROW_ON_ERROR));
        [, $item, $body] = explode("\n", Errors::envelope($clean, str_repeat('0', 32), ['name' => 't', 'version' => '0']));
        self::assertSame(strlen($body), json_decode($item, true)['length']);
        self::assertSame($expected, json_decode($body, true));
    }
}
