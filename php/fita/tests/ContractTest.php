<?php

declare(strict_types=1);

namespace FitaSh\Tests;

use FitaSh\Internal\Errors;
use FitaSh\Internal\Flags;
use FitaSh\Internal\Keys;
use FitaSh\Internal\Redact;
use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;

/**
 * The contract shared by all the SDKs (`contract/` at the root of the repository): the test reads the files, not a
 * copy. `FITA_CONTRACT_DIR` points to another directory (the mirror's CI, for example).
 */
final class ContractTest extends TestCase
{
    /** @return array<string, mixed> */
    private static function load(string $name): array
    {
        $dir = getenv('FITA_CONTRACT_DIR') ?: dirname(__DIR__, 3) . '/contract';
        $raw = file_get_contents($dir . '/' . $name);
        self::assertIsString($raw, 'could not find ' . $dir . '/' . $name);

        return json_decode($raw, true, 512, JSON_THROW_ON_ERROR);
    }

    /** @return iterable<string, array{array<string, mixed>}> */
    public static function flagCases(): iterable
    {
        foreach (self::load('flags.json')['cases'] as $i => $case) {
            yield sprintf('%02d %s', $i, $case['name']) => [$case];
        }
    }

    /** @param array<string, mixed> $case */
    #[DataProvider('flagCases')]
    public function testFlags(array $case): void
    {
        $got = Flags::evaluate($case['flag'], $case['context']);
        self::assertSame($case['expected']['variant'], $got['variant']);
        self::assertSame($case['expected']['value'], $got['value']);
    }

    public function testFlagBuckets(): void
    {
        foreach (self::load('flags.json')['buckets'] as $b) {
            self::assertSame($b['bucket'], Flags::bucket($b['key'], $b['id']), $b['key'] . ':' . $b['id']);
        }
    }

    public function testNumberAsTextLikeJs(): void
    {
        foreach ([[30.0, '30'], [0.5, '0.5'], [0.1 + 0.2, '0.30000000000000004'], [1e21, '1e+21'], [1.5e-7, '1.5e-7'], [-12.25, '-12.25'], [123456789012.0, '123456789012'], [0.000001, '0.000001']] as [$n, $text]) {
            self::assertSame($text, Flags::text($n));
        }
        self::assertSame('true', Flags::text(true));
        self::assertSame('', Flags::text(null));
    }

    /** @return iterable<string, array{array<string, mixed>}> */
    public static function textCases(): iterable
    {
        foreach (self::load('redact.json')['text'] as $case) {
            yield $case['name'] => [$case];
        }
    }

    /** @param array<string, mixed> $case */
    #[DataProvider('textCases')]
    public function testRedactText(array $case): void
    {
        self::assertSame($case['expected'], (new Redact(['patterns' => $case['patterns']]))->text($case['input']));
    }

    /** @return iterable<string, array{array<string, mixed>}> */
    public static function objectCases(): iterable
    {
        foreach (self::load('redact.json')['objects'] as $case) {
            yield $case['name'] => [$case];
        }
    }

    /**
     * The object turned into text.
     *
     * @param array<string, mixed> $case
     */
    #[DataProvider('objectCases')]
    public function testRedactObjectsInText(array $case): void
    {
        $policy = new Redact(self::options($case['options'] ?? []));
        $got = $policy->text($case['input']);
        self::assertSame($case['expected'], $got);
        // text that is already redacted goes through again (an error's message placed in a field) without changing
        self::assertSame($got, $policy->text($got));
    }

    /**
     * The contract's options, with each expression as PHP writes it.
     *
     * @param array<string, mixed> $options
     * @return array<string, mixed>
     */
    private static function options(array $options): array
    {
        if (isset($options['fields'])) {
            $options['fields'] = array_map(
                static fn ($f) => is_array($f) ? ['regex' => '/' . str_replace('/', '\/', $f['regex']) . '/'] : $f,
                $options['fields'],
            );
        }

        return $options;
    }

    /** @return iterable<string, array{array<string, mixed>}> */
    public static function costCases(): iterable
    {
        foreach (['cost', 'objects_cost'] as $kind) {
            foreach (self::load('redact.json')[$kind] as $case) {
                yield $kind . ': ' . $case['name'] => [$case];
            }
        }
    }

    /**
     * The text comes from outside: the URL of a request must not stop the app.
     *
     * @param array<string, mixed> $case
     */
    #[DataProvider('costCases')]
    public function testRedactTextIsLinear(array $case): void
    {
        $join = static fn (array $parts): string => implode('', array_map(static fn (array $p): string => str_repeat($p[0], $p[1]), $parts));
        $given = $join($case['input']);
        $policy = new Redact();
        foreach (['1', '0'] as $jit) {
            $before = ini_set('pcre.jit', $jit);
            $start = hrtime(true);
            $got = $policy->text($given);
            $ms = (hrtime(true) - $start) / 1e6;
            ini_set('pcre.jit', (string) $before);
            self::assertSame($join($case['expected']), $got);
            self::assertLessThan(self::load('redact.json')['cost_max_ms'], $ms);
        }
    }

    /** The contract's value with the maps as objects, as JSON writes them. */
    private static function asJson(mixed $value): string
    {
        return Errors::json($value);
    }

    /** @return iterable<string, array{array<string, mixed>}> */
    public static function fieldCases(): iterable
    {
        foreach (self::load('redact.json')['fields'] as $case) {
            yield $case['name'] => [$case];
        }
    }

    /** @param array<string, mixed> $case */
    #[DataProvider('fieldCases')]
    public function testRedactFields(array $case): void
    {
        $policy = new Redact(self::options($case['options']));
        $raw = json_decode(json_encode($case['input'], JSON_THROW_ON_ERROR), false);
        self::assertSame(
            json_encode(json_decode(json_encode($case['expected']), false), JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES | JSON_PRESERVE_ZERO_FRACTION),
            self::asJson($policy->clean($raw)),
        );
        self::assertSame($case['refused'], $policy->refused);
        // the same data as a PHP array, which is how the app usually passes it
        self::assertEquals(json_decode(json_encode($case['expected'])), json_decode(self::asJson($policy->cleanFields($case['input']))));
    }

    /** @return iterable<string, array{array<string, mixed>}> */
    public static function limitCases(): iterable
    {
        foreach (self::load('redact.json')['limits'] as $case) {
            yield $case['name'] => [$case];
        }
    }

    /** @param array<string, mixed> $case */
    #[DataProvider('limitCases')]
    public function testRedactLimits(array $case): void
    {
        $policy = new Redact();
        self::assertEquals(json_decode(json_encode($case['expected'])), json_decode(self::asJson($policy->cleanFields($case['input']))));
    }

    /** @return iterable<string, array{array<string, mixed>}> */
    public static function idCases(): iterable
    {
        foreach (self::load('redact.json')['ids'] as $case) {
            yield $case['name'] => [$case];
        }
    }

    /** @param array<string, mixed> $case */
    #[DataProvider('idCases')]
    public function testRedactIds(array $case): void
    {
        $policy = new Redact();
        self::assertEquals(json_decode(json_encode($case['expected'])), json_decode(self::asJson($policy->cleanItem($case['type'], $case['input']))));
    }

    public function testKeys(): void
    {
        $keys = self::load('keys.json');
        foreach ($keys['keys'] as $case) {
            $got = Keys::parse($case['input']);
            if ($case['expected']['error'] ?? false) {
                self::assertIsString($got, $case['input']);
            } else {
                self::assertSame($case['expected'], $got);
            }
        }
        foreach ($keys['hosts'] as $case) {
            self::assertSame($case['expected'], Keys::safeHost($case['input']), $case['input']);
        }
        foreach ($keys['regions'] as $case) {
            self::assertSame($case['expected'], Keys::regionHost($case['region']));
        }
    }

    public function testErrorChains(): void
    {
        foreach (self::load('errors.json')['chains'] as $case) {
            $error = null;
            foreach (array_reverse($case['chain']) as $link) {
                $class = '\\' . $link['type'];
                $error = class_exists($class) && is_subclass_of($class, \Throwable::class) || $class === '\\Error'
                    ? new $class($link['value'], 0, $error)
                    : new \Exception($link['value'], 0, $error);
            }
            $got = array_map(static fn (array $v): array => ['type' => $v['type'], 'value' => $v['value']], Errors::exceptionValues($error));
            self::assertSame($case['expected'], $got, $case['name']);
        }
    }

    public function testEnvelopeLengthInBytes(): void
    {
        foreach (self::load('errors.json')['envelopes'] as $case) {
            $raw = Errors::envelope($case['event'], $case['event']['event_id'], ['name' => 'x', 'version' => '0']);
            [, $item, $body] = explode("\n", $raw);
            self::assertSame($case['expected_length'], json_decode($item, true)['length']);
            self::assertSame($case['expected_length'], strlen($body));
        }
    }
}
