<?php

declare(strict_types=1);

namespace FitaSh\Tests;

use FitaSh\Internal\Address;
use FitaSh\Internal\Burst;
use FitaSh\Internal\Device;
use FitaSh\Internal\ErrorDetails;
use FitaSh\Internal\Errors;
use FitaSh\Internal\Heartbeat;
use FitaSh\Internal\IgnoreErrors;
use FitaSh\Internal\LogLine;
use FitaSh\Internal\Person;
use FitaSh\Internal\Redact;
use FitaSh\Internal\Routine;
use FitaSh\Internal\Trail;
use FitaSh\Tests\Support\Contract;
use FitaSh\Tests\Support\DriverError;
use FitaSh\Tests\Support\GroupError;
use PHPUnit\Framework\TestCase;

/** The rules every SDK follows (`contract/`), each against the part that applies it. */
final class RulesContractTest extends TestCase
{
    use Contract;

    public function testPersonContexts(): void
    {
        foreach (self::load('person.json')['contexts'] as $case) {
            $id = Person::id($case['id']);
            $got = Person::context($id === '' ? null : $id, Person::traits($case['traits']), $case['request_device'] ?? null);
            self::assertEquals($case['expected'], $got, $case['name']);
        }
    }

    public function testPersonIds(): void
    {
        foreach (self::load('person.json')['ids'] as $case) {
            self::assertSame($case['expected'] ?? '', Person::id($case['id']), $case['name']);
        }
        self::assertSame('', Person::id(NAN));
        self::assertSame('', Person::id(true));
        self::assertSame('', Person::id(['u_1']));
        self::assertSame('', Person::id(new class () {
            public function __toString(): string
            {
                throw new \RuntimeException('no text');
            }
        }));
    }

    public function testPersonKept(): void
    {
        foreach (self::load('person.json')['kept'] as $case) {
            self::assertEquals($case['expected'], Person::kept(Person::traits($case['traits']), $case['keep_properties']), $case['name']);
        }
        self::assertSame([], Person::kept(Person::traits(['name' => 'Ana']), ['name']), 'the name stays in the app');
    }

    public function testDevices(): void
    {
        foreach (self::load('devices.json')['cases'] as $case) {
            self::assertSame($case['expected'], Device::of($case['user_agent']), $case['user_agent']);
        }
        self::assertNull(Device::of(null));
    }

    public function testRoutine(): void
    {
        $contract = self::load('routine.json');
        self::assertSame($contract['default_paths'], Routine::DEFAULT_PATHS);
        foreach ($contract['cases'] as $case) {
            $routine = new Routine(($case['routine'] ?? false) ? [] : Routine::paths($case['extra']), false);
            self::assertSame($case['expected'], $routine->covers('GET', $case['path']), $case['path'] . ': ' . $case['note']);
        }
    }

    public function testStaticAssets(): void
    {
        $contract = self::load('static-assets.json');
        foreach ($contract['cases'] as $case) {
            $routine = new Routine([], $case['ignore_static_assets'] ?? true);
            self::assertSame($case['expected'], $routine->covers($case['method'], $case['path']), $case['path'] . ': ' . $case['note']);
        }
        $routine = new Routine();
        foreach ($contract['extensions'] as $extension) {
            self::assertTrue($routine->covers('GET', '/a.' . $extension), $extension);
        }
        foreach ([...$contract['metadata_paths'], ...$contract['build_files']] as $path) {
            self::assertTrue($routine->covers('GET', $path), $path);
        }
        foreach ($contract['build_folders'] as $folder) {
            self::assertTrue($routine->covers('GET', $folder . 'x.map'), $folder);
        }
    }

    public function testLogLines(): void
    {
        $contract = self::load('log-lines.json');
        $policy = new Redact();
        foreach ($contract['cases'] as $case) {
            $got = LogLine::read($case['line'], $case['level']);
            $expected = $case['expected'];
            if ($expected['fields'] === null) {
                self::assertNull($got, $case['name']);
                continue;
            }
            self::assertNotNull($got, $case['name']);
            self::assertSame([$expected['message'], $expected['level']], [$got['message'], $got['level']], $case['name']);
            self::assertEquals($expected['fields'], json_decode(Errors::json($policy->cleanFields($got['fields'])), true), $case['name']);
        }
        foreach ($contract['names']['levels'] as $name => $level) {
            self::assertSame($level, LogLine::read('{"level":"' . $name . '"}', 'info')['level'] ?? null, $name);
        }
        $size = $contract['max_bytes'];
        self::assertNotNull(LogLine::read('{"message":"' . str_repeat('a', $size - 14) . '"}', 'info'));
        self::assertNull(LogLine::read('{"message":"' . str_repeat('a', $size - 13) . '"}', 'info'));
    }

    public function testBurst(): void
    {
        foreach (self::load('burst.json')['cases'] as $case) {
            $burst = new Burst($case['limits']['max'], $case['limits']['period_ms'] / 1000);
            $kept = $summaries = [];
            $flushed = false;
            $flush = static function () use ($burst, &$summaries): void {
                $dropped = $burst->drain();
                if ($dropped > 0) {
                    $summaries[] = ['before' => 'flush', 'dropped' => $dropped];
                }
            };
            foreach ($case['logs'] as $i => $at) {
                if (!$flushed && $case['flush_at'] !== null && $at > $case['flush_at']) {
                    $flushed = true;
                    $flush();
                }
                $got = $burst->admit($at / 1000, in_array($case['levels'][$i] ?? 'info', ['warn', 'error'], true));
                if ($got['dropped'] > 0) {
                    $summaries[] = ['before' => $i, 'dropped' => $got['dropped']];
                }
                if ($got['keep']) {
                    $kept[] = $i;
                }
            }
            if (!$flushed && $case['flush_at'] !== null) {
                $flush();
            }
            self::assertSame($case['kept'], $kept, $case['name']);
            self::assertSame($case['summaries'], $summaries, $case['name']);
        }
    }

    public function testBreadcrumbs(): void
    {
        $contract = self::load('breadcrumbs.json');
        foreach ($contract['urls'] as $case) {
            self::assertSame($case['expected'], Address::clean($case['input']), $case['name']);
            self::assertSame($case['full'], Address::clean($case['input'], true), $case['name']);
        }
        foreach ($contract['secret_hosts'] as $host) {
            self::assertSame('https://' . str_replace('*', 'acme', $host) . '/[redacted]', Address::clean('https://' . str_replace('*', 'acme', $host) . '/a/b'));
        }
        self::assertSame($contract['levels'], Trail::LEVELS);
        self::assertSame([$contract['max'], $contract['message_max']], [Trail::MAX, Trail::MAX_TEXT]);
        $trail = new Trail();
        for ($i = 0; $i <= $contract['max']; $i++) {
            $trail->log(1.0, 'warn', "step\n  " . $i, new Redact());
        }
        $trail->log(1.0, 'info', str_repeat('a', 301), new Redact());
        $crumbs = $trail->values();
        self::assertCount($contract['max'], $crumbs);
        self::assertSame(['step 2', 'warning'], [$crumbs[0]['message'] ?? null, $crumbs[0]['level'] ?? null]);
        self::assertSame(str_repeat('a', 299) . '…', $crumbs[49]['message'] ?? null);
    }

    public function testIgnoreErrors(): void
    {
        foreach (self::load('ignore_errors.json')['cases'] as $case) {
            $ignore = new IgnoreErrors(self::patterns($case['patterns']), static fn (string $m) => self::fail($m));
            self::assertSame($case['ignored'], $ignore->matches($case['error']['type'], $case['error']['message']), $case['name']);
        }
    }

    public function testErrorDetails(): void
    {
        $contract = self::load('error_details.json');
        foreach ($contract['cases'] as $case) {
            $error = null;
            foreach (array_reverse($case['chain']) as $link) {
                $error = new DriverError($link, $error);
            }
            $got = [];
            foreach (ErrorDetails::of($error) as $name => $value) {
                $got['error.' . $name] = $value;
            }
            self::assertEquals($case['expected'], $got, $case['name']);
        }
        $all = array_fill_keys($contract['names'], str_repeat('x', $contract['max_text'] + 1));
        self::assertEquals(array_fill_keys($contract['names'], str_repeat('x', $contract['max_text'])), ErrorDetails::of(new DriverError($all)));

        $deep = new DriverError(['table' => 'deep']);
        for ($i = 1; $i < $contract['max_errors']; $i++) {
            $deep = new DriverError([], $deep);
        }
        self::assertSame(['table' => 'deep'], ErrorDetails::of($deep));
        self::assertSame([], ErrorDetails::of(new DriverError([], $deep)));
    }

    public function testErrorsInsideAGroupAndNothing(): void
    {
        $contract = self::load('error_details.json');
        foreach ($contract['groups'] as $case) {
            $inside = array_map(static fn (string $m): \RuntimeException => new \RuntimeException($m), $case['errors']);
            self::assertSame($case['expected'], array_column(Errors::exceptionValues(new GroupError($case['message'], $inside)), 'value'), $case['name']);
        }
        [$nothing] = Errors::exceptionValues(null);
        self::assertSame('Error', $nothing['type']);
        self::assertStringStartsWith($contract['nothing'], $nothing['value']);
    }

    public function testHeartbeats(): void
    {
        $contract = self::load('heartbeats.json');
        self::assertSame($contract['max_slug'], Heartbeat::MAX_SLUG);
        foreach ($contract['cases'] as $case) {
            $duration = isset($case['duration_ms']) ? $case['duration_ms'] / 1000 : null;
            $body = Heartbeat::body($case['slug'], $case['status'] ?? 'ok', $duration, 'production', 'v1');
            if ($case['expected'] === null) {
                self::assertNull($body, $case['name']);
                continue;
            }
            self::assertNotNull($body);
            self::assertMatchesRegularExpression('/\A[0-9a-f]{32}\z/', (string) $body['check_in_id']);
            self::assertEquals($case['expected'] + ['environment' => 'production', 'release' => 'v1'], array_diff_key($body, ['check_in_id' => 0]), $case['name']);
        }
    }
}
