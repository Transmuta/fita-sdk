<?php

declare(strict_types=1);

namespace FitaSh\Tests;

use FitaSh\Internal\DriverText;
use FitaSh\Internal\Errors;
use FitaSh\Internal\QueryLog;
use FitaSh\Internal\Redact;
use FitaSh\Internal\Trail;
use FitaSh\Tests\Support\Contract;
use FitaSh\Tests\Support\FakeClient;
use FitaSh\Tests\Support\Growth;
use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;

/** What a driver writes in a text and never leaves the app (`contract/driver_text.json`). */
final class DriverTextTest extends TestCase
{
    use Contract;
    use FakeClient;

    /** No option lets it through. */
    private const REDACT = ['patterns' => false, 'allow' => ['password', 'why']];

    /** @return iterable<string, array{array<string, string>}> */
    public static function cases(): iterable
    {
        foreach (['passwords', 'rows', 'statements'] as $kind) {
            foreach (self::load('driver_text.json')[$kind] as $case) {
                yield $kind . ': ' . $case['name'] => [$case];
            }
        }
    }

    public function testEveryCaseIsRead(): void
    {
        $contract = self::load('driver_text.json');
        foreach (['passwords' => 17, 'rows' => 117, 'statements' => 96, 'query_loggers' => 16, 'query_logs' => 167, 'items' => 22, 'steps' => 4, 'cost' => 40] as $kind => $least) {
            self::assertGreaterThanOrEqual($least, count($contract[$kind]), $kind);
        }
    }

    /** @param array<string, string> $case */
    #[DataProvider('cases')]
    public function testTheContract(array $case): void
    {
        $policy = new Redact(self::REDACT);
        self::assertSame($case['expected'], $policy->text($case['input']));
        self::assertSame($case['expected'], $policy->text($case['expected']));
    }

    public function testTheLogOfAQuery(): void
    {
        $policy = new Redact(self::REDACT);
        foreach (self::load('driver_text.json')['query_logs'] as $case) {
            $log = static fn (string $text): mixed => $policy->cleanItem('log', ['message' => $text] + array_filter(['logger' => $case['logger'] ?? null]))->message;
            self::assertSame($case['expected'], $log($case['input']), $case['name']);
            self::assertSame($case['expected'], $log($case['expected']), $case['name']);
        }
    }

    public function testTheLoggersOfQueries(): void
    {
        foreach (self::load('driver_text.json')['query_loggers'] as $name) {
            self::assertTrue(QueryLog::isLogger($name), $name);
            self::assertTrue(QueryLog::isLogger(strtoupper($name) . '.x'), $name);
            self::assertTrue(QueryLog::isLogger($name . ':x'), $name);
            self::assertFalse(QueryLog::isLogger($name . 'x'), $name);
            self::assertFalse(QueryLog::isLogger('x.' . $name), $name);
        }
        self::assertFalse(QueryLog::isLogger(['ecto']));
    }

    public function testTheItems(): void
    {
        $policy = new Redact(self::REDACT);
        foreach (self::load('driver_text.json')['items'] as $case) {
            $clean = static fn (array $item): mixed => json_decode(Errors::json($policy->cleanItem($case['type'], $item)), true);
            self::assertSame($case['expected'], $clean($case['input']), $case['name']);
            self::assertSame($case['expected'], $clean($case['expected']), $case['name']);
        }
    }

    public function testAStepHidesBeforeItIsCut(): void
    {
        $steps = self::load('driver_text.json')['steps'];
        self::assertNotSame([], $steps);
        foreach ($steps as $case) {
            $trail = new Trail();
            $trail->log(1.0, 'info', $case['input'], new Redact());
            self::assertSame($case['expected'], $trail->values()[0]['message'], $case['name']);
        }
    }

    /** @return iterable<string, array{array<string, mixed>}> */
    public static function costs(): iterable
    {
        foreach (self::load('driver_text.json')['cost'] as $case) {
            yield $case['name'] => [$case];
        }
    }

    /** @param array<string, mixed> $case */
    #[DataProvider('costs')]
    public function testItIsLinear(array $case): void
    {
        $policy = new Redact(self::REDACT);
        $limits = self::load('driver_text.json')['cost_growth'];
        foreach (['1', '0'] as $jit) {
            $before = ini_set('pcre.jit', $jit);
            $got = $policy->text(Growth::text($case['input']));
            $ratio = Growth::ratio($limits, $case['input'], $policy->text(...));
            ini_set('pcre.jit', (string) $before);
            self::assertSame(Growth::text($case['expected']), $got);
            self::assertLessThanOrEqual($limits['max_ratio'], $ratio);
        }
    }

    public function testWhatTheContractDoesNotSay(): void
    {
        $long = str_repeat('ã', 980);
        foreach ([
            // a line of Postgres's with nothing in it, at the end
            "x\nDETAIL:  " => "x\nDETAIL:  [redacted]",
            "x\nLINHA 1: ana\nDETALHE:  bia\n\t... 3 more" => "x\nLINHA 1: [redacted]\nDETALHE:  [redacted]\n\t... 3 more",
            // the columns count in characters, and stop at the line
            "Key ($long)=(ana) already exists." => "Key ($long)=([redacted]) already exists.",
            "Key ($long$long)=(1)" => "Key ($long$long)=(1)",
            "f (a\nb)=(1)" => "f (a\nb)=(1)",
            'syntax error at or near "' => 'syntax error at or near "',
            'invalid input syntax for type uuid: \"a\"' => 'invalid input syntax for type uuid: \"[redacted]"',
            'invalid input syntax for type uuid' => 'invalid input syntax for type uuid',
            "Failing row contains (1, ana" => 'Failing row contains ([redacted]',
            "select 'a\\'b' from x - bad" => "select '[redacted]' from x - bad",
            "select 1 - 'ana - x" => "select [redacted] - '[redacted] - x",
            // sentences the contract has no case for, or that the redaction of a field called token hides too
            'malformed record literal: "(ana"' => 'malformed record literal: "[redacted]"',
            'unrecognized token: "\'ana"' => 'unrecognized token: "[redacted]"',
            'E("x\nparams: ana")' => 'E("x\nparams: [redacted]',
            // the value has a line break and the sentence goes on, and one that ends in its own line
            "Duplicate entry 'ana\nof the shop' for key 'k' of 'x'" => "Duplicate entry '[redacted]' for key 'k' of 'x'",
            "Duplicate entry 'ana' for key 'k' for key 'x'" => "Duplicate entry '[redacted]' for key 'x'",
            'invalid input syntax for type integer: "ana"\nthe "shop" is open' => 'invalid input syntax for type integer: "[redacted]"\nthe "shop" is open',
            // a statement: a quote with no end, in a text that was cut and after what is already hidden, and an update
            "SQL [select 'ana]; b…" => "SQL [select '[redacted]",
            "SQL [select '[redacted]" => "SQL [select '[redacted]",
            "SQL [select 'ana ã" => "SQL [select '[redacted]",
            "x:\n update t\tset a = 'ana'" => "x:\n update t\tset a = '[redacted]'",
            "x:\nupdate " . str_repeat('ã', 300) . " set a = 'ana'" => "x:\nupdate " . str_repeat('ã', 300) . " set a = '[redacted]'",
            "x:\nupdate " . str_repeat('ã', 301) . " set a = 'ana'" => "x:\nupdate " . str_repeat('ã', 301) . " set a = 'ana'",
            "x:\nupdate t\nx y set a = 'ana'" => "x:\nupdate t\nx y set a = 'ana'",
            "x:\nINSERT  INTO t values ('ana')" => "x:\nINSERT  INTO t values ('[redacted]')",
            "x:\ninsert t values ('ana')" => "x:\ninsert t values ('ana')",
            // Laravel's, without the end of the statement
            'bad (Connection: pgsql, SQL: select ana' => 'bad (Connection: pgsql, SQL: [redacted]',
            'x started at position 7 in SQL select a' => 'x started at position 7 in SQL [redacted]',
            // what is no value, at the end of the text or with nothing in it
            'malformed array literal: ""' => 'malformed array literal: ""',
            'invalid input syntax for type integer: ' => 'invalid input syntax for type integer: ',
            'invalid port "' => 'invalid port "',
            // an unusual space ends the word that is wrong, as any other
            "SqliteError: selec\u{3000} 'ana', 7 from people - near \"selec\": syntax error" => "SqliteError: selec\u{3000} '[redacted]', [redacted] from people - near \"selec\": syntax error",
            "Duplicate entry 'ana\nof the shop" => "Duplicate entry '[redacted]",
            // up to 100 characters, and not over the line
            'http://shop:a ' . str_repeat('ã', 98) . '@db' => 'http://shop:[redacted]@db',
            'http://shop:a ' . str_repeat('ã', 99) . '@db' => 'http://shop:a ' . str_repeat('ã', 99) . '@db',
            "http://shop:a\nb@db" => "http://shop:a\nb@db",
        ] as $given => $clean) {
            self::assertSame($clean, DriverText::hide($given));
        }
    }

    /**
     * Where each piece of the rule ends. `{300}` is 300 times `ã`, `<20>` is 20 spaces, and `null` means that the text
     * stays.
     */
    public function testTheLimitsOfAStatement(): void
    {
        $grow = static fn (string $text): string => (string) preg_replace_callback(
            '/([{<])(\d+)[}>]/',
            static fn (array $m): string => str_repeat($m[1] === '<' ? ' ' : 'ã', (int) $m[2]),
            $text,
        );
        foreach ([
            ["x:\ninsert or ignore into t(a) values (7)", "x:\ninsert or ignore into t(a) values ([redacted])"],
            ["x:\ninsert a b c d into t(a) values (7)", null],
            ["x:\ninsert into {300}(a) values (7)", "x:\ninsert into {300}(a) values ([redacted])"],
            ["x:\ninsert into {301}(a) values (7)", null],
            ["x:\ninsert<20>into t values (7)", "x:\ninsert<20>into t values ([redacted])"],
            ["x:\ninsert<21>into t values (7)", null],
            ["x:\n<20>replace into t set a = 7", "x:\n<20>replace into t set a = [redacted]"],
            ["x:\n<21>replace into t set a = 7", null],
            ["x:\ninsert into t valuesx (7)", null],
            ["x:\ninsert into \"a b\".`c d`.[e f] default values 7", "x:\ninsert into \"a b\".`c d`.[e f] default values [redacted]"],
            ["x:\ninsert into \"a\nb\" values (7)", null],
            ["x:\ninsert into \"{100}\" values (7)", "x:\ninsert into \"[redacted]\" values ([redacted])"],
            ["x:\ninsert into \"{101}\" values (7)", null],
            ["x:\nmerge into t as a using b on 7", "x:\nmerge into t as a using b on [redacted]"],
            ["x:\nmerge into t using b on 7", "x:\nmerge into t using b on [redacted]"],
            ["x:\nmerge into t a b using b on 7", null],
            ["x:\nmerge into t as a usingb on 7", null],
            ["x:\nupdate {299} set a = 7", "x:\nupdate {299} set a = [redacted]"],
            ["x:\nupdate {300} set a = 7", "x:\nupdate {300} set a = [redacted]"],
            ["x:\nupdate {301} set a = 7", null],
            ["x:\nupdate t set {300}= 7", "x:\nupdate t set {300}= [redacted]"],
            ["x:\nupdate t set {301}= 7", null],
            ["x:\nupdate t set a b = 7", null],
            ["x:\nupdate set a = 7", null],
            ["x:\ndelete from t where a = 7", "x:\ndelete from t where a = [redacted]"],
            ["x:\ndelete from t as u using b where 7", "x:\ndelete from t as u using b where [redacted]"],
            ["x:\ndelete from t returning 7", "x:\ndelete from t returning [redacted]"],
            ["x:\ndelete from the list 7", null],
            ["x:\nwith recursive t (a, b) as not materialized (select 7)", "x:\nwith recursive t (a, b) as not materialized (select [redacted])"],
            ["x:\nwith t as materialized (select 7)", "x:\nwith t as materialized (select [redacted])"],
            ["x:\nwith t as (select 7)", "x:\nwith t as (select [redacted])"],
            ["x:\nwith t(a(b)) as (select 7)", null],
            ["x:\nwith t as such 7", null],
            ["x:\ncall a.b(7)", "x:\ncall a.b([redacted])"],
            ["x:\ncall me 7", null],
            ["x:\ncall " . str_repeat('a', 300) . '(7)', "x:\ncall " . str_repeat('a', 300) . '([redacted])'],
            ["x:\ncall " . str_repeat('a', 301) . '(7)', null],
            ["x:\nselect " . str_repeat('a', 300) . ', 7', "x:\nselect " . str_repeat('a', 300) . ', [redacted]'],
            ["x:\nselect " . str_repeat('a', 301) . ', 7', null],
            ['Failed query: select 7, a.', 'Failed query: select [redacted], a.'],
            ['http://u:a5,b@h.example', 'http://u:[redacted]@h.example'],
            ['x://u:a=b@h.example', 'x://u:[redacted]@h.example'],
            ["bad\nDETAIL:  Key x.\n", "bad\nDETAIL:  [redacted]"],
            ["https://a.example/x postgres://u:password@b.example", "https://a.example/x postgres://u:[redacted]@b.example"],
            ["http://[::1]:80 postgres://u:password@b.example", "http://[::1]:80 postgres://u:[redacted]@b.example"],
            ["x://b:c redis://u:p w@b.example kafka://u:password@c.example", "x://b:[redacted]@b.example kafka://u:[redacted]@c.example"],
            ["x://b:c\nredis://u:password@b.example", "x://b:c\nredis://u:[redacted]@b.example"],
            ["Failing row contains (7, a) b, c).\nx", "Failing row contains ([redacted]).\nx"],
            ["\\nselect 7, 8 - bad", "\\nselect [redacted], [redacted] - bad"],
            ["Failed query: x = 'a''', b", "Failed query: x = '[redacted]', b"],
            ["Failed query: x = 'a''''c', b", "Failed query: x = '[redacted]', b"],
            // in standard SQL the first quote closes the value, and the second opens another one
            ["Failed query: x = 'a\\'', b", "Failed query: x = '[redacted]"],
            ["selec 7 - near \\\"selec\\\": syntax error", "selec [redacted] - near \\\"selec\\\": syntax error"],
            ["x selec 7 - {240} near \\\"selec\\\"", "x selec [redacted] - {240} near \\\"selec\\\""],
            ["x:\nupdate ãset a = 7", null],
            ["x:\nupdate ã set a = 7", "x:\nupdate ã set a = [redacted]"],
            ["x:\nupdate  set a = 7", null],
            ['postgres://u:{98} b@h.example', 'postgres://u:[redacted]@h.example'],
            ['postgres://u:{99} b@h.example', null],
            ["x:\ncreate user ana identified by 7", "x:\ncreate user ana identified by [redacted]"],
            ["x:\nalter role ana password 7", "x:\nalter role ana password [redacted]"],
            ["x:\nalter role ana passwords 7", null],
            ["x:\ncreate user ana 7", null],
            ["x:\ncreate user \nana password 7", "x:\ncreate user \nana password [redacted]"],
            ["x:\nselect 'ana'", "x:\nselect '[redacted]'"],
            ["x:\nselect (select 7)", "x:\nselect (select [redacted])"],
            ["x:\nselect ( 7 + 1)", "x:\nselect ( [redacted] + [redacted])"],
            ["x:\nselect (a) 7", null],
            ["x:\nselect 7", null],
            ["x:\nselect 7 as a", "x:\nselect [redacted] as a"],
            ["x:\nselect 7 asa", null],
            ["x:\nselect 7, 8", "x:\nselect [redacted], [redacted]"],
            ["x:\nselect 7::int", "x:\nselect [redacted]::int"],
            ["x:\nselect 7 - 1", "x:\nselect [redacted] - [redacted]"],
            ["x:\nselect 7 - a", null],
            ["x:\nselect a, 7", "x:\nselect a, [redacted]"],
            ["x:\nselect a * 7", "x:\nselect a * [redacted]"],
            ["x:\nselect a *7", null],
            ["x:\nselect a - 7", null],
            ["x:\nselect a != 7", "x:\nselect a != [redacted]"],
            ["x:\nselect a || 7", "x:\nselect a || [redacted]"],
            ["x:\nselect a b 7", null],
            ["x:\nselect a 7 from t", "x:\nselect a [redacted] from t"],
            ["x:\nselect a 7 from 8", null],
            ["x:\nselect a 7 from \\\"t\\\"", "x:\nselect a [redacted] from \\\"t\\\""],
            ["x:\nselect a 7 fromt", null],
            ["x:\n\\n\\tselect\\r7,\\n8", "x:\n\\n\\tselect\\r[redacted],\\n[redacted]"],
            ['saving: insert into t values (7) - bad 8', 'saving: insert into t values ([redacted]) - bad 8'],
            ['saving 7: update t set a = \'x - y\' - bad 8', 'saving 7: update t set a = \'[redacted]\' - bad 8'],
            ['selecting 7, 8 - bad', null],
            ['select a 7 - from t', null],
            ["select a 7 from t - bad\n    at f (a.js:7) - x", "select a [redacted] from t - bad\n    at f (a.js:7) - x"],
            ["select 7, 8 - bad\n  at x select 9, 9 - worse", "select [redacted], [redacted] - bad\n  at x select [redacted], [redacted] - worse"],
            ['selec 7 - near "selec": syntax error', 'selec [redacted] - near "selec": syntax error'],
            ['xselec 7 selec 8 - ERROR near \'selec\'', 'xselec 7 selec [redacted] - ERROR near \'selec\''],
            ['select a plan 7 - near "7"', 'select a plan [redacted] - near "7"'],
            ['x 7 - near "x', 'x [redacted] - near "x'],
            ['x 7 - {247} near "x"', 'x [redacted] - {247} near "x"'],
            ['x 7 - {248} near "x"', null],
            ["x 7 - a\n near \"x\"", null],
            ['x\\nselect 7, 8 - bad', 'x\\nselect [redacted], [redacted] - bad'],
            ['select 7, \'a - bad \'b', 'select [redacted], \'[redacted] - bad \'b'],
            ["[SQL: select a1, b.1c, \$1, ?2, :3, @p4, #tmp5, #6, #.7, c[8:9], -1.5e-3, 0x1F, .5e+2 x]\n", "[SQL: select a1, b.1c, \$1, ?2, :3, @p4, #tmp5, #[redacted], #[redacted], c[[redacted]:[redacted]], -[redacted], [redacted], [redacted] x]\n"],
            ["[SQL: select \$\$ana\$\$, \$t\$bia\$t\$, \$1\$, \$, \$a@\$ana\$a@\$]\n", '[SQL: select [redacted], [redacted], $1$, $, [redacted]'],
            ["[SQL: select \$t\$ana]\nx", '[SQL: select [redacted]'],
            ["[SQL: select \$a@\$.5 7]\nx", "[SQL: select \$a@\$.5 [redacted]]\nx"],
            ['[SQL: a\\n7\\q7]\\nb 7', '[SQL: a\\n[redacted]\\q7]\\nb 7'],
            ['Failed query: 7\\nparams: 8', 'Failed query: [redacted]\\nparams: [redacted]'],
            ["### SQL: 7\n### x 8", "### SQL: [redacted]\n### x 8"],
            ['SQL [a[1] 7] 8', 'SQL [a[[redacted]] [redacted]] 8'],
            ['SQL [$t$ana]; b', 'SQL [[redacted]]; b'],
            ['executing SQL [7]', null],
            ['[a] [select 7, 8] 9', '[a] [select [redacted], [redacted]] 9'],
            ['bad SQL grammar [7] 8', 'bad SQL grammar [[redacted]] 8'],
            ['no such column: ana', null],
            ['no such column: ana bia, x', null],
            ['no such column: ana)', null],
            ['no such column: ana)b', 'no such column: [redacted]'],
            ['no such column: ana…', null],
            ['no such column: ana…b', 'no such column: [redacted]'],
            ["no such column: ana@x\nb", "no such column: [redacted]\nb"],
            ['no such column: ', null],
            ['no such column: \'x\'', null],
            ['unknown operator: $ana@', 'unknown operator: [redacted]'],
            ['Unknown expression $a: b', null],
            ['no such column: ana\\nb', null],
            ['Unknown database \'a b\'', null],
            ['Unknown database \'a@b\' x\' y', 'Unknown database \'[redacted]\' y'],
            ['Unknown column \'a@b\' in \'where\'', 'Unknown column \'[redacted]\' in \'where\''],
            ['Unknown column \'a\' in \'where\'', null],
            ['relation "a@b" does not exist', 'relation "[redacted]" does not exist'],
            ['relation "{301}" does not exist', 'relation "[redacted]" does not exist'],
            ["x` invocation:\n{1996}{\n a: 7\n\nbad", "x` invocation:\n{1996}{\n[redacted]\n\nbad"],
            ["x` invocation:\n{1997}{\n a: 7\n\nbad", null],
            ['x` invocation {\\n a: 7\\n\\nbad', 'x` invocation {\\n[redacted]\\n\\nbad'],
            ['Cannot create field {287} in element {a: 7}', 'Cannot create field {287} in element {[redacted]}'],
            ['Cannot create field {288} in element {a: 7}', null],
            ['unknown command `ana`, with args beginning with: `bia` `x`', 'unknown command `[redacted]`, with args beginning with: `[redacted]`'],
            ['started at position Q in SQL ana. Expected x', null],
        ] as [$given, $clean]) {
            self::assertSame($grow($clean ?? $given), DriverText::hide($grow($given)), $given);
        }
    }

    /** The look that lets a text go as it is has to know every character with something to hide around it. */
    public function testAShortSecretWithNoOtherSignIsHidden(): void
    {
        $policy = new Redact([]);
        foreach ([
            'eyJabc.eyJdef.ghi' => '[redacted]',
            'token=abcdef' => 'token=[redacted]',
            "\u{A0}token=abcdef" => "\u{A0}token=[redacted]",
            'Bearer abcdefghijklmnopqrstuvwx' => 'Bearer [redacted]',
            "Bearer\tabcdefghijklmnopqrstuvwx" => "Bearer\t[redacted]",
            '52998224725' => '[redacted]',
            'checkout' => 'checkout',
        ] as $given => $clean) {
            self::assertSame($clean, $policy->text((string) $given));
        }
    }

    public function testNoTextOfADriverLeavesTheApp(): void
    {
        $texts = [
            'cannot connect to postgres://shop:password@db.example:5432/shop',
            "Duplicate entry 'ana@example.com' for key 'users.email'",
            'saving: Key (email)=(ana@example.com) already exists.',
        ];
        $c = $this->client(['redact' => self::REDACT]);
        $c->beginRequest('GET');
        foreach ($texts as $text) {
            $c->info($text);
            $c->warn('a field', ['why' => $text, $text => 1, 'deep' => ['list' => [$text]]]);
            $c->error('an error', new \RuntimeException($text));
            $c->captureError(new \DomainException('outside', 0, new \RuntimeException($text)), ['why' => $text]);
            $c->captureError(new \DomainException($text));
        }
        $c->flush();
        $logs = $this->http->items('/v1/logs');
        $errors = $this->http->to('/api/1/envelope/');
        self::assertCount(9, $logs);
        self::assertCount(6, $errors);
        $sent = implode("\n", array_column($this->http->requests, 'body'));
        self::assertStringNotContainsString('ana@example.com', $sent);
        self::assertStringNotContainsString('shop:password', $sent);
        self::assertSame('cannot connect to postgres://shop:[redacted]@db.example:5432/shop', $logs[0]['message']);
        self::assertSame($logs[0]['message'], $logs[1]['why']);
        $event = json_decode(explode("\n", (string) $errors[1]['body'])[2], true);
        self::assertSame($logs[0]['message'], $event['exception']['values'][0]['value']);
        self::assertSame($logs[0]['message'], $event['breadcrumbs']['values'][0]['message']);
    }

    /** The spaces outside ASCII, and the characters that only some languages take for one: a value goes on after those. */
    public function testAnUnusualSpaceDoesNotLetASecretThrough(): void
    {
        $policy = new Redact();
        $points = [0xA0, 0xFEFF, 0x1680, ...range(0x2000, 0x200A), 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0x85, ...range(0x1C, 0x1F)];
        foreach ($points as $point) {
            $s = mb_chr($point);
            foreach ([
                "{{$s}token:abc1{$s}}", "Authorization:{$s}Bearer{$s}abc1abc1{$s}abc1",
                "http://shop:a{$s}abc1@db.example/x", "{$s}http://shop:abc1@db.example{$s}",
            ] as $text) {
                self::assertStringNotContainsString('abc1', $policy->text($text), dechex($point));
            }
            self::assertStringNotContainsString('abc1', (string) json_encode($policy->cleanFields(["{$s}password{$s}" => 'abc1'])));
            if ($point >= 0xA0) {
                foreach (["{$s}token=abc1", "a{$s}password=abc1", "http://shop:{$s}password=@abc1", "a {$s}api_key=abc1{$s}"] as $text) {
                    self::assertStringNotContainsString('abc1', $policy->text($text), dechex($point));
                }
                foreach (["Bearer{$s}abc1abc1", "{token{$s}:abc1}", "a{$s}{$s}token=abc1"] as $text) {
                    $trail = new Trail();
                    $trail->log(1.0, 'info', $text, new Redact());
                    self::assertStringNotContainsString('abc1', $policy->text($trail->values()[0]['message'] ?? 'abc1'));
                }
            }
            // these are no space for a value: what comes after them is still the value
            if ($point < 0xA0) {
                $trail = new Trail();
                $trail->log(1.0, 'info', "token=abc1{$s}def", new Redact());
                self::assertSame('token=[redacted]', $policy->text("token=abc1{$s}def"));
                self::assertSame('token=[redacted]', $policy->text($trail->values()[0]['message'] ?? ''));
            }
        }
    }
}
