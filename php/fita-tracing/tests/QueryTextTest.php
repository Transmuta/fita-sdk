<?php

declare(strict_types=1);

namespace FitaSh\Tracing\Tests;

use FitaSh\Internal\MongoCommands;
use FitaSh\Tests\Support\Contract;
use FitaSh\Tests\Support\Growth;
use FitaSh\Tracing\Commands;
use FitaSh\Tracing\QueryText;
use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;

/** The values of a span's query (`queries`, `query_names`, `query_spans` and `query_cost`, in `contract/driver_text.json`). */
final class QueryTextTest extends TestCase
{
    use Contract;

    public function testTheContractsQueriesAndNames(): void
    {
        $contract = self::load('driver_text.json');
        self::assertGreaterThanOrEqual(56, count($contract['queries']));
        self::assertGreaterThanOrEqual(4, count($contract['query_names']));
        foreach ($contract['queries'] as $case) {
            self::assertSame($case['expected'], QueryText::hide($case['input'], $case['system'] ?? '', $case['operation'] ?? ''), $case['name']);
            // Laravel's query goes through it twice
            self::assertSame($case['expected'], QueryText::hide($case['expected'], $case['system'] ?? '', $case['operation'] ?? ''), $case['name']);
        }
        foreach ($contract['query_names'] as $case) {
            $attributes = ['db.system' => $case['system'] ?? '', 'db.statement' => $case['query']];
            self::assertSame($case['expected'], QueryText::hideSpan($case['span'], $attributes)[0], $case['name']);
        }
    }

    public function testTheContractsSpans(): void
    {
        $cases = self::load('driver_text.json')['query_spans'];
        self::assertGreaterThanOrEqual(8, count($cases));
        foreach ($cases as $case) {
            $expected = [$case['expected']['name'], $case['expected']['attributes']];
            self::assertSame($expected, QueryText::hideSpan($case['span']['name'], $case['span']['attributes']), $case['name']);
            self::assertSame($expected, QueryText::hideSpan(...$expected), $case['name']);
        }
    }

    public function testTheCommandsAreTheContracts(): void
    {
        $contract = self::load('driver_text.json');
        foreach ([
            'redis_commands' => Commands::REDIS,
            'redis_modules' => Commands::REDIS_MODULES,
            'mongodb_commands' => MongoCommands::ON_COLLECTION . ' ' . MongoCommands::OTHERS,
            'mongodb_on_collection' => MongoCommands::ON_COLLECTION,
        ] as $name => $own) {
            self::assertNotSame([], $contract[$name]);
            self::assertEqualsCanonicalizing($contract[$name], explode(' ', $own), $name);
        }
    }

    /** @return iterable<string, array{array<string, mixed>}> */
    public static function costs(): iterable
    {
        foreach (self::load('driver_text.json')['query_cost'] as $case) {
            yield $case['name'] => [$case];
        }
    }

    /** @param array<string, mixed> $case */
    #[DataProvider('costs')]
    public function testTheCostStaysLow(array $case): void
    {
        $limits = self::load('driver_text.json')['cost_growth'];
        $hide = static fn (string $text): string => QueryText::hide($text, $case['system'] ?? '');
        self::assertTrue(Growth::text($case['expected']) === $hide(Growth::text($case['input'])));
        self::assertLessThanOrEqual($limits['max_ratio'], Growth::ratio($limits, $case['input'], $hide));
    }

    public function testATokenInAQueryGoesWhole(): void
    {
        self::assertSame('select a from t where b = Bearer [redacted] and c = ?', QueryText::hide('select a from t where b = Bearer abcd-4932-efgh and c = 1', 'postgresql'));
    }

    public function testWhatTheContractDoesNotSay(): void
    {
        foreach ([
            ['', '', ''],
            // the end of the text in the middle of each piece
            ['postgresql', "select q'", 'select ?'],
            ['postgresql', "select q'é1é' , é", 'select ? , é'],
            ['postgresql', "a '1\\", 'a ?'],
            ['postgresql', '$tag', '$tag'],
            ['mysql', '$$1$$ $7', '? $7'],
            ['postgresql', "E'a\\' b', c", '?, c'],
            ['', "'a\\\\', b", '?, b'],
            ['', '[{"a": 1}]', '[{"a": "?"}]'],
            ['', "'a\\' , b", '?'],
            ['mysql', "'a\\' , b', c", '?, c'],
            ['', '/*/', '/*?'],
            ['', 'a /**/ b', 'a /*?*/ b'],
            ['', '.5 a', '? a'],
            ['', "\$100 a", "\$100 a"],
            ['', "\"a\"'7'", "\"a\"?"],
            ['', "q'<a>' 'b' c", "? ? c"],
            ['', "q'!a!' 'b' c", "? ? c"],
            ['', "nq'{a}' c", "? c"],
            ['', "\"a\" \"b\" c", "\"a\" \"b\" c"],
            ['', 'a /* b /* c */', 'a /*?*/'],
            ['mysql', 'a --', 'a -- ?'],
            ['mysql', "a --\u{A0}7", 'a -- ?'],
            ['postgresql', '0x1e+5 1e+5 1e+', '?+? ? ?+'],
            ['postgresql', "select \"\" from users.2fa, 'a' u'b'", 'select "" from users.2fa, ? u?'],
            ['elasticsearch', "'a", '"?"'],
            ['mongodb', "'a", '?'],
            ['mongodb', '{"a" : -.5}', '{"a" : -"?"}'],
            ['mongodb', '{"a', '{"?"'],
            ['mongodb', "{\"a\"\u{A0}: 7}", "{\"a\"\u{A0}: \"?\"}"],
            ['REDIS', ' get  ', 'get'],
            ['redis', '', '?'],
            ['redis', "\u{A0}get\u{2003}session:7", 'get session:?'],
            ['redis', "json.set a:1 7\nXYZ", 'json.set a:?'],
            ['redis', "json.set ?\nget ? ?", "json.set ?\nget ? ?"],
            ['redis', "get ?\nana ?", 'get ?'],
            ['redis', 'json. 7', '?'],
            ['redis', 'json.' . str_repeat('a', 21), '?'],
            ['redis', 'ana.set 7', '?'],
            ['mongodb', '', ''],
            ['mongodb', ' db.users.find({_id: 7})', ' db.users.find({_id: "?"})'],
            ['mongodb', 'ana {n: 7}', '? {n: "?"}'],
            ['mongodb', 'ana', '?'],
            ['mongodb', '{ "find" : \'users\', "find": "ana"}', '{ "find" : \'users\', "find": "?"}'],
            ['mongodb', '{"find": users}', '{"find": users}'],
            ['mongodb', '{"find": "us', '{"find": "?"'],
            ['mongodb', '{"find": "a,b"}', '{"find": "?"}'],
            ['mongodb', '{"ping": "users"}', '{"ping": "?"}'],
            ['mongodb', '{x "find": "users"}', '{x "find": "?"}'],
            ['mongodb', '[-7e+2 {"find": "users"}]', '["?" {"find": "users"}]'],
            ['postgresql', '#7 #tmp1 #7e+5', '#? #tmp1 #?'],
            ['redis', 'get ' . str_repeat('a', 41) . ':7', 'get ?'],
            ['redis', str_repeat('a', 31) . ' 7', '?'],
        ] as [$system, $query, $expected]) {
            self::assertSame($expected, QueryText::hide($query, $system), $query);
        }
        // what comes after the longest text that goes out is not read
        self::assertLessThan(132_000, strlen(QueryText::hide('7, ' . str_repeat('name ', 100_000), '')));
        self::assertLessThan(264_000, strlen(QueryText::hide(str_repeat("'a',", 200_000), '')));
        // the span's name that is the start of the query, and the new attribute before the old one
        self::assertSame('select ?', QueryText::hideSpan('select 7', ['db.statement' => 'select 7 from t'])[0]);
        // a word is only hidden where it is a whole one, and two attributes may say two operations
        $attributes = ['db.system' => 'redis', 'db.operation.name' => 'get ana', 'db.operation' => 'Ana', 'db.query.text' => 7];
        self::assertSame(
            ['anas ? ana_ ?', ['db.system' => 'redis', 'db.operation.name' => 'get ?', 'db.operation' => '?', 'db.query.text' => 7]],
            QueryText::hideSpan('anas ANA ana_ ana', $attributes),
        );
        $attributes = ['db.system.name' => 'mysql', 'db.system' => 'postgresql', 'db.statement' => 'select "a"'];
        self::assertSame('select ?', QueryText::hideSpan('x', $attributes)[1]['db.statement']);
    }
}
