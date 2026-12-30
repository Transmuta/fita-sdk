<?php

declare(strict_types=1);

namespace FitaSh\Tests;

use FitaSh\Internal\DriverText;
use FitaSh\Internal\Errors;
use FitaSh\Internal\Redact;
use FitaSh\Internal\Trail;
use FitaSh\Tests\Support\Contract;
use FitaSh\Tests\Support\Growth;
use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;

/** What MongoDB's own drivers log of each command (`contract/command_log.json`). */
final class CommandLogTest extends TestCase
{
    use Contract;

    private const LEAD = 'commandName find requestId 7 command ';

    /** No option lets it through. */
    private static function policy(): Redact
    {
        return new Redact(['patterns' => false, 'allow' => ['password']]);
    }

    public function testEveryCaseIsRead(): void
    {
        $contract = self::load('command_log.json');
        foreach (['texts' => 46, 'items' => 15, 'cuts' => 5, 'cost' => 8] as $kind => $least) {
            self::assertGreaterThanOrEqual($least, count($contract[$kind]), $kind);
        }
    }

    public function testTheTexts(): void
    {
        $policy = self::policy();
        foreach (self::load('command_log.json')['texts'] as $case) {
            self::assertSame($case['expected'], $policy->text($case['input']), $case['name']);
            self::assertSame($case['expected'], $policy->text($case['expected']), $case['name']);
        }
    }

    public function testTheItems(): void
    {
        $policy = self::policy();
        foreach (self::load('command_log.json')['items'] as $case) {
            $clean = static fn (array $item): mixed => json_decode(Errors::json($policy->cleanItem($case['type'], $item)), true);
            self::assertSame($case['expected'], $clean($case['input']), $case['name']);
            self::assertSame($case['expected'], $clean($case['expected']), $case['name']);
        }
    }

    public function testADocumentCutAnywhereGoesWhole(): void
    {
        $policy = self::policy();
        foreach (self::load('command_log.json')['cuts'] as $document) {
            for ($size = 1; $size < strlen($document); $size++) {
                $cut = substr($document, 0, $size) . '...';
                self::assertSame(Redact::REDACTED, self::field($cut), $cut);
                foreach ([$cut, json_encode($cut, JSON_THROW_ON_ERROR)] as $written) {
                    self::assertSame(self::LEAD . Redact::REDACTED, $policy->text(self::LEAD . $written . ' serverPort 27017'), $written);
                }
            }
        }
    }

    /** @return iterable<string, array{array<string, mixed>}> */
    public static function costs(): iterable
    {
        foreach (self::load('command_log.json')['cost'] as $case) {
            yield $case['name'] => [$case];
        }
    }

    /** @param array<string, mixed> $case */
    #[DataProvider('costs')]
    public function testItIsLinear(array $case): void
    {
        $policy = self::policy();
        $limits = self::load('driver_text.json')['cost_growth'];
        foreach (['1', '0'] as $jit) {
            $before = ini_set('pcre.jit', $jit);
            $got = $policy->text(Growth::text($case['input']));
            $ratio = Growth::ratio($limits, $case['input'], $policy->text(...));
            ini_set('pcre.jit', (string) $before);
            self::assertTrue(Growth::text($case['expected']) === $got);
            self::assertLessThanOrEqual($limits['max_ratio'], $ratio);
        }
    }

    public function testWhatTheContractDoesNotSay(): void
    {
        foreach ([
            // the characters written out
            self::LEAD . '"{\u0022find\u0022: \x22people\x22, \"a\": \"\ud83d\ude00 \ud83d\"}"' => self::LEAD . '"{\"find\": \"people\", \"a\": \"?\"}"',
            self::LEAD . '"{\b\f\r\t\"find\": \u00zz \x"' => self::LEAD . '[redacted]',
            self::LEAD . '\'{\n"find": "people"}\'' => self::LEAD . "'{\n" . '\\\\\"find\\\\\": \\\\\"people\\\\\"}' . "'",
            self::LEAD . '{"find": "a\" x' => self::LEAD . '[redacted]',
            // Elixir's, with a colour, a word that ends in it, and one that is not its log
            "\x1b[36mCMD find \"people\" [a: 41] db=1ms" => "\x1b[36mCMD find \"people\" [redacted] db=1ms",
            'xCMD find "people" [a: 41] db=1ms' => 'xCMD find "people" [a: 41] db=1ms',
            'CMD run - now; CMD find 7 [a: 41 db=x' => 'CMD run - now; CMD find 7 [redacted]',
            'CMD ping - [a: 41 db=1ms] db=ana db=2.5e-3m' => 'CMD ping - [redacted] db=1ms] db=ana db=2.5e-3m',
            // what libmongoc writes by itself, with MONGODB_LOG_COMMAND
            'MONGODB_LOG Debug command { "message" : "Command started", "requestId" : 3, "commandName" : "insert", "command" : "{ \"insert\" : \"people\", \"documents\" : [ { \"name\" : \"ana\" } ] }" }' => 'MONGODB_LOG Debug command { "message" : "?", "requestId" : "?", "commandName" : "?", "command" : "?" }',
            // with a colour, which goes out of the log of a query
            "[0.1ms] [rows:1] \x1b[34mSELECT * FROM t WHERE a = 'ana' AND b = 'Command started a b {'" => "[0.1ms] [rows:1] SELECT * FROM t WHERE a = '[redacted]' AND b = '[redacted]",
            // an id that starts with a number
            'commandName a requestId 7-b command {"c": "d"}' => 'commandName a requestId 7-b command {"c": "d"}',
            'commandName a requestId 7f command {"c": "d"}' => 'commandName a requestId 7f command {"c": "d"}',
        ] as $given => $clean) {
            self::assertSame(str_replace('\\\\\\"', '\\"', $clean), str_replace('\\\\\\"', '\\"', DriverText::hide($given)));
        }
    }

    public function testAColourInsideAnotherIsTakenOutOnce(): void
    {
        foreach ([1, 2, 3000] as $n) {
            $start = hrtime(true);
            $got = DriverText::hide("QUERY OK db=0.5ms SELECT a FROM t WHERE b = 'ana' " . str_repeat("\x1b", $n) . str_repeat('[0m', $n) . ' Command started find shop {"a": "bia"}');
            self::assertLessThan(2e9, hrtime(true) - $start);
            self::assertDoesNotMatchRegularExpression('/ana|bia/', $got);
            self::assertSame($n > 1, $got === Redact::REDACTED, $got);
        }
    }

    public function testATextInsideAnother(): void
    {
        $written = '{"find": "people", "filter": {"name": "ana"}}';
        $clean = '{"find": "people", "filter": {"name": "?"}}';
        for ($level = 1; $level <= 5; $level++) {
            $written = json_encode($written, JSON_THROW_ON_ERROR);
            $clean = json_encode($clean, JSON_THROW_ON_ERROR);
            self::assertSame(self::LEAD . ($level > 4 ? substr($clean, 0, 15) . Redact::REDACTED : $clean), DriverText::hide(self::LEAD . $written));
        }
    }

    public function testTheFields(): void
    {
        self::assertSame('{"[redacted]": "?", "token": "[redacted]"}', self::field('{"52998224725": 1, "token": "a"}'));
        self::assertSame(Redact::REDACTED, self::field(new \ArrayObject(['find' => 'people'])));
        self::assertSame('done', self::field('done', 7.5));
        self::assertSame('done', self::field('done', null));
        // longer than what goes out: what comes after it was not read
        self::assertSame(Redact::REDACTED, self::field('{"insert":"people","documents":[' . str_repeat('7,', 50_000) . '41771]}'));
    }

    public function testAStepHidesBeforeItIsCut(): void
    {
        $trail = new Trail();
        $trail->log(1.0, 'info', 'commandName insert requestId 7 command {"insert":"people","documents":[{"name":"ana"}],"note":"' . str_repeat('x', 400) . '"}', new Redact());
        self::assertSame('commandName insert requestId 7 command {"insert":"people","documents":[{"name":"?"}],"note":"?"}', $trail->values()[0]['message']);
    }

    private static function field(mixed $command, mixed $request = 7): mixed
    {
        return (new Redact())->cleanItem('log', ['message' => 'm', 'commandName' => 'find', 'requestId' => $request, 'command' => $command])->command;
    }
}
