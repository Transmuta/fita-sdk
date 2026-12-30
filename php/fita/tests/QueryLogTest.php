<?php

declare(strict_types=1);

namespace FitaSh\Tests;

use FitaSh\Internal\DriverMessage;
use FitaSh\Internal\DriverText;
use FitaSh\Internal\MysqlErrors;
use FitaSh\Internal\Redact;
use FitaSh\Tests\Support\Contract;
use FitaSh\Tests\Support\FakeClient;
use FitaSh\Tests\Support\Growth;
use PHPUnit\Framework\TestCase;

/** The queries that PHP's own libraries and apps log, in the shapes that `contract/driver_text.json` does not have. */
final class QueryLogTest extends TestCase
{
    use Contract;
    use FakeClient;

    /** What Laravel's query log keeps, from `DB::getQueryLog()`. */
    private const LOGGED = ['query' => 'select * from "people" where "email" = ? and a = \'bia\'', 'bindings' => ['o\'ana "x" ) (', 41771, null], 'time' => 0.51];

    public function testWhatPhpWritesOfAQuery(): void
    {
        foreach ([
            // how apps write Laravel's, in a `DB::listen`
            'Query: select * from t where a = ? | Bindings: ana, sometime, 41771 | Time: 0.5ms' => 'Query: select * from t where a = ? | Bindings: [redacted] | Time: 0.5ms',
            'Query: select * from t where a = ? | Bindings: ana' => 'Query: select * from t where a = ? | Bindings: [redacted]',
            // Doctrine's middleware, through a logger that puts the values in the text
            'Executing statement: insert into t values (?, ?) (parameters: array{"1":"ana, types: x)","2":41}, types: array{"1":2,"2":1})' => 'Executing statement: insert into t values (?, ?) (parameters: [redacted], types: array{"1":2,"2":1})',
            'Executing statement: insert into t values (?) (parameters: ["ana"])' => 'Executing statement: insert into t values (?) (parameters: [redacted])',
            'Executing statement: insert into t values (?) (parameters: ["ana' => 'Executing statement: insert into t values (?) (parameters: [redacted]',
            "Executing query: select * from t where a = 'ana' and b = 7" => "Executing query: select * from t where a = '[redacted]' and b = [redacted]",
            "Executing query: selct * from t where a = 'ana'" => "Executing query: selct * from t where a = '[redacted]'",
            // Monolog's line in JSON
            '{"message":"select * from t where a = ?","context":["ana",41771],"level":100}' => '{"message":"select * from t where a = ?","context":[[redacted]],"level":100}',
            '{"message":"select * from t where a = ?","context":{"bindings":["ana"],"time":0.5}}' => '{"message":"select * from t where a = ?","context":{"bindings":[[redacted]],"time":0.5}}',
            // what looks like parameters goes further than the first statement
            "x: select a from t where b = 1 [\"a\nselect 'bia' from t where c = 'ana'\"]" => null,
        ] as $given => $clean) {
            $out = DriverText::hide($given);
            self::assertDoesNotMatchRegularExpression('/ana|bia|4177/', $out, $given);
            if ($clean !== null) {
                self::assertSame($clean, $out);
            }
        }
    }

    public function testTheQueryLogTurnedIntoText(): void
    {
        $policy = new Redact();
        $plain = ['bindings' => ['ana', 41771, null]] + self::LOGGED;
        foreach ([var_export([self::LOGGED], true), print_r([self::LOGGED], true), print_r([$plain], true), (string) json_encode([self::LOGGED])] as $i => $text) {
            $out = $policy->text('queries: ' . $text);
            self::assertDoesNotMatchRegularExpression('/ana|bia|4177/', $out);
            self::assertStringContainsString('where', $out);
            // `print_r` escapes no quote: a loose one in a value may take what comes after it too
            if ($i !== 1) {
                self::assertStringContainsString('time', $out);
            }
        }
        self::assertSame("array (\n  'query' => 'select * from t where a = ?',\n  'bindings' => \n  array ([redacted]),\n)", $policy->text(var_export(['query' => 'select * from t where a = ?', 'bindings' => ['ana']], true)));
        // a text that was cut
        self::assertSame('{"message":{"query":"select * from t where a = ?","bindings":[[redacted]]}}', $policy->text('{"message":{"query":"select * from t where a = ?","bindings":["ana",41]}}'));
        // a quote of the query is escaped in the text of a `var_export`
        self::assertSame("array (\n  'query' => 'select \\'[redacted]\\' as a, b from t where c = \\'[redacted]\\'\\'[redacted]\\' and d = ?',\n)", $policy->text(var_export(['query' => "select 'o\\'ana' as a, b from t where c = 'it''s' and d = ?"], true)));
        self::assertSame("['query' => 'select * from t where a = ?', 'bindings' => array ([redacted]", $policy->text("['query' => 'select * from t where a = ?', 'bindings' => array (0 => 'ana"));
        self::assertSame("[query] => select a from t where a = ?\n[bindings] => Array\n(\n[redacted]", $policy->text("[query] => select a from t where a = ?\n[bindings] => Array\n(\n    [0] => ana"));
    }

    public function testAnAppsOwnLogStays(): void
    {
        foreach ([
            'my bindings: ana',
            'Query: how many plans | Bindings: 3',
            'Executing statement: the plan (parameters: 3)',
            'Executing query: 5 of 7',
            var_export(['query' => 'ana 5', 'bindings' => [1]], true),
            print_r(['query' => 'ana 5', 'bindings' => [1]], true),
            '{"message":"select a plan","context":["ana"]}',
            '{"message":"five of 7","args":[1],"context":{"a":1}}',
            'User Load balancer (2ms)',
            'called with args=(1, 2)',
        ] as $text) {
            self::assertSame($text, DriverText::hide($text));
        }
    }

    public function testTheLoggerReachesTheLogAndTheStep(): void
    {
        $c = $this->client();
        $c->beginRequest('GET');
        $c->info('Executing statement: {sql}', ['logger' => 'doctrine', 'sql' => 'insert into t values (?)', 'params' => ['ana'], 'types' => [2]]);
        $c->info('["ana", 41771]', ['logger' => 'sqlalchemy.engine.Engine']);
        $c->info('["ana", 41771]', ['logger' => 'app']);
        $c->captureError(new \RuntimeException('x'));
        $c->flush();
        $logs = $this->http->items('/v1/logs');
        self::assertSame(['insert into t values (?)', '[redacted]', [2]], [$logs[0]['sql'], $logs[0]['params'], $logs[0]['types']]);
        self::assertSame(['[[redacted]]', '["ana", 41771]'], [$logs[1]['message'], $logs[2]['message']]);
        $event = json_decode(explode("\n", (string) $this->http->to('/api/1/envelope/')[0]['body'])[2], true);
        self::assertSame(['Executing statement: {sql}', '[[redacted]]', '["ana", 41771]'], array_column($event['breadcrumbs']['values'], 'message'));
    }

    /** The number in the middle of a token isn't a value of the statement: without it, the rest no longer looks like one. */
    public function testATokenInsideAStatementGoesWhole(): void
    {
        foreach (['Bearer abcd-4932-efgh-77-ij' => 'Bearer [redacted]', 'eyJab-4932-cd.eyJef-77-gh.ij-41-kl' => '[redacted]'] as $token => $hidden) {
            $in = "select * from t where a = $token and b = 1";
            $out = "select * from t where a = $hidden and b = [redacted]";
            $redact = new Redact();
            foreach (['', 'gorm'] as $logger) {
                self::assertSame($out, $redact->cleanItem('log', ['message' => $in, 'logger' => $logger])->message);
            }
            self::assertSame("updaet t set a = $hidden", $redact->cleanItem('log', ['message' => "updaet t set a = $token", 'logger' => 'gorm'])->message);
            self::assertSame("a = $hidden and b = [redacted]", $redact->cleanItem('log', ['message' => 'q', 'sql' => 'select 1 from t', 'where' => "a = $token and b = 1"])->where);
            self::assertSame($out, $redact->text(DriverMessage::of(new \RuntimeException($in))));
            $c = $this->client();
            $c->beginRequest('GET');
            $c->info($in);
            $c->captureError(new \RuntimeException('x'));
            $c->flush();
            self::assertStringContainsString((string) json_encode($out), (string) $this->http->to('/api/1/envelope/')[0]['body']);
            $this->http->requests = [];
        }
    }

    /** The message of a driver's error is cleaned before the rest of its event, and the names the app added count there too. */
    public function testTheAppsOwnNamesCountInTheMessageOfAnError(): void
    {
        $redact = new Redact(['voucher']);
        $error = new \PDOException('SQLSTATE[42601]: select * from t where voucher = ab-4932-cd and b = 1');
        self::assertSame('SQLSTATE[42601]: select * from t where voucher = [redacted] and b = [redacted]', $redact->text(DriverMessage::of($error, $redact)));
        self::assertSame('voucher = [redacted] and b = [redacted]', $redact->cleanItem('log', ['message' => 'q', 'sql' => 'select 1 from t', 'where' => 'voucher = ab-4932-cd and b = 1'])->where);
    }

    /** The logger's name says that more goes, and never that less does. */
    public function testTheLoggersNameNeverHidesLess(): void
    {
        foreach ([
            "[db] select * from t where a = 'ana'" => "[[redacted]] select * from t where a = '[redacted]'",
            "(pool 1) update t set a = 'ana' where b = 41" => "([redacted]) update t set a = '[redacted]' where b = [redacted]",
            "[db] select * from t where a = 'ana'\nLINE 1: select * from t where a = 'ana'" => "[[redacted]] select * from t where a = '[redacted]'\nLINE [redacted]: [redacted]",
        ] as $text => $want) {
            self::assertSame($want, (new Redact())->cleanItem('log', ['message' => $text, 'logger' => 'gorm'])->message);
        }
        $item = ['message' => 'SQL executed', 'logger' => 'gorm', 'trace' => ['duration' => '0.1ms', 'rows' => 0, 'sql' => 'select * from people where email = "ana"']];
        $clean = json_decode((string) json_encode((new Redact())->cleanItem('log', $item)), true);
        self::assertSame('select * from people where email = "[redacted]"', $clean['trace']['sql']);
    }

    /** A dash or a semicolon starts another statement only in a text that has something of a database's. */
    public function testEveryStatementOfTheText(): void
    {
        foreach ([
            'job 7 - insert into people (a) values (5)' => 'job 7 - insert into people (a) values (5)',
            'job 7; delete from people where a = 5' => 'job 7; delete from people where a = 5',
            "Duplicate entry 'ana' for key 'x'; delete from people where a = 5" => "Duplicate entry '[redacted]' for key 'x'; delete from people where a = [redacted]",
            "Duplicate entry 'ana' for key 'x' caused by delete from people where a = 5" => "Duplicate entry '[redacted]' for key 'x' caused by delete from people where a = [redacted]",
            // a text turned into capitals
            'UPDATE\NPEOPLE JOIN B SET A = ? WHERE I=5: Error 1062 (23000): Duplicate' => 'UPDATE\NPEOPLE JOIN B SET A = ? WHERE I=[redacted]: Error 1062 (23000): Duplicate',
        ] as $given => $clean) {
            self::assertSame($clean, DriverText::hide($given));
        }
    }

    /** In an ORM's logger, what a value has in it does not start another query, and lets nothing before it through. */
    public function testAValueThatLooksLikeALog(): void
    {
        $sql = "insert into t values ('ana', 41771), ('[0.1ms] [rows:1] x', 7)";
        $item = (new Redact())->cleanItem('log', ['message' => 'SQL', 'logger' => 'gorm', 'sql' => $sql]);
        self::assertSame("insert into t values ('[redacted]', [redacted]), ('[redacted]'[redacted]", $item->sql);
    }

    public function testTheErrorsOfMysql(): void
    {
        foreach ([
            [new \RuntimeException('SQLSTATE[HY000]: General error: 3819 Check constraint \'c\' is violated.'), true],
            [new \RuntimeException('SQLSTATE[23000]: Integrity constraint violation: 4025 CONSTRAINT `c` failed'), true],
            [new \RuntimeException('SQLSTATE[HY000]: General error: 1 no such table: t'), false],
            [['code' => 'ER_DUP_ENTRY'], true],
            [['error.errno' => 1062, 'error.sqlState' => '23000'], true],
            [['stack' => 'at /app/node_modules/mysql2/lib/a.js:1'], true],
            [(object) ['name' => 'PgError', 'code' => '23505'], false],
            ['ER_DUP_ENTRY', false],
        ] as [$error, $is]) {
            self::assertSame($is, MysqlErrors::isOne($error));
        }
        self::assertTrue(MysqlErrors::isIn(['exception' => ['values' => [['stacktrace' => ['frames' => [['filename' => 'node_modules/mysql2/a.js']]]]]]]));
        self::assertFalse(MysqlErrors::isIn(['exception' => ['values' => [['stacktrace' => ['frames' => [['filename' => 'a.js']]]]]]]));
    }

    public function testItIsLinear(): void
    {
        $policy = new Redact();
        $limits = self::load('driver_text.json')['cost_growth'];
        foreach (["'query' => array (", '[query] => select a, 7 [bindings] => Array' . "\n(\n", '[query] => ', '| Bindings: ', "' does not appear to be an IPv4 or IPv6 ", '{"message":"select a, 7","context":[', "Executing query: select 7 (parameters: "] as $piece) {
            self::assertLessThanOrEqual($limits['max_ratio'], Growth::ratio($limits, [[$piece, 1000]], $policy->text(...)), $piece);
        }
    }
}
