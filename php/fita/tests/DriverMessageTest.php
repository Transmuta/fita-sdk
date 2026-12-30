<?php

declare(strict_types=1);

namespace FitaSh\Tests;

use FitaSh\Internal\DriverMessage;
use FitaSh\Internal\ErrorDetails;
use FitaSh\Internal\Redact;
use FitaSh\Tests\Support\Contract;
use FitaSh\Tests\Support\FakeClient;
use FitaSh\Tests\Support\QueryError;
use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;

/** PHP's database drivers write the row in the error's message: what of it goes to Fita. */
final class DriverMessageTest extends TestCase
{
    use Contract;
    use FakeClient;

    /** @param array<int, mixed>|null $info */
    private static function pdo(string $message, ?array $info): \PDOException
    {
        return new class ($message, $info) extends \PDOException {
            /** @param array<int, mixed>|null $info */
            public function __construct(string $message, ?array $info)
            {
                parent::__construct($message);
                $this->errorInfo = $info;
                $this->code = $info[0] ?? 0;
            }
        };
    }

    /** @return iterable<string, array{string, int, string, string, array<string, string>}> */
    public static function messages(): iterable
    {
        yield 'Postgres, a repeated value' => [
            '23505', 7, "ERROR:  duplicate key value violates unique constraint \"users_email_key\"\nDETAIL:  Key (email)=(ana@example.com) already exists.",
            'ERROR:  duplicate key value violates unique constraint "users_email_key"', ['constraint' => 'users_email_key'],
        ];
        yield 'Postgres, a null' => [
            '23502', 7, "ERROR:  null value in column \"name\" of relation \"users\" violates not-null constraint\nDETAIL:  Failing row contains (1, null, ana@example.com).",
            'ERROR:  null value in column "name" of relation "users" violates not-null constraint', ['column' => 'name', 'table' => 'users'],
        ];
        yield 'Postgres, a text in a number' => [
            '22P02', 7, "ERROR:  invalid input syntax for type integer: \"ana@example.com\"\nCONTEXT:  unnamed portal parameter $1 = '...'",
            'ERROR:  invalid input syntax for type integer: "[redacted]"', [],
        ];
        yield 'Postgres, a value with a line of its own' => [
            '22P02', 7, "ERROR:  invalid input syntax for type integer: \"ana\nexample\"",
            'ERROR:  invalid input syntax for type integer: "[redacted]"', [],
        ];
        yield 'Postgres, a missing table' => [
            '42P01', 7, "ERROR:  relation \"orders\" does not exist\nLINE 1: SELECT * FROM orders WHERE email = 'ana@example.com'\n                      ^",
            'ERROR:  relation "orders" does not exist', ['table' => 'orders'],
        ];
        yield 'Postgres, a value where the query broke' => [
            '42601', 7, "ERROR:  syntax error at or near \"'ana@example.com'\"\nLINE 1: select 1 'ana@example.com'\n                 ^",
            'ERROR:  syntax error at or near "[redacted]"', [],
        ];
        yield 'Postgres, a word where the query broke' => [
            '42601', 7, "ERROR:  syntax error at or near \"frm\"\nLINE 1: select 'ana@example.com' frm\n                                 ^",
            'ERROR:  syntax error at or near "frm"', [],
        ];
        yield 'MySQL, a repeated value' => [
            '23000', 1062, "Duplicate entry 'ana@example.com' for key 'users.users_email_unique'",
            "Duplicate entry '[redacted]' for key 'users.users_email_unique'", ['constraint' => 'users_email_unique'],
        ];
        yield 'MySQL, a value with quotes in it' => [
            '23000', 1062, "Duplicate entry 'o'hara' for key 'x' for key 'users.name'",
            "Duplicate entry '[redacted]' for key 'users.name'", ['constraint' => 'name'],
        ];
        yield 'MySQL, a foreign key' => [
            '23000', 1452, 'Cannot add or update a child row: a foreign key constraint fails (`shop`.`orders`, CONSTRAINT `orders_user_id` FOREIGN KEY (`user_id`) REFERENCES `users` (`id`))',
            'Cannot add or update a child row: a foreign key constraint fails (`shop`.`orders`, CONSTRAINT `orders_user_id` FOREIGN KEY (`user_id`) REFERENCES `users` (`id`))',
            ['schema' => 'shop', 'table' => 'orders', 'constraint' => 'orders_user_id'],
        ];
        yield 'MySQL, a text in a number' => [
            'HY000', 1366, "Incorrect integer value: 'ana@example.com' for column 'age' at row 1",
            "Incorrect integer value: '[redacted]' for column 'age' at row 1", [],
        ];
        yield 'MySQL, a syntax error' => [
            '42000', 1064, "You have an error in your SQL syntax; check the manual for the right syntax to use near 'ana@example.com'' at line 1",
            "You have an error in your SQL syntax; check the manual for the right syntax to use near '[redacted]' at line 1", [],
        ];
        yield 'SQLite' => [
            '23000', 19, 'UNIQUE constraint failed: users.email',
            'UNIQUE constraint failed: users.email', ['table' => 'users', 'column' => 'email'],
        ];
    }

    /** @param array<string, string> $names */
    #[DataProvider('messages')]
    public function testTheValuesStayOutAndTheNamesGo(string $state, int $errno, string $said, string $clean, array $names): void
    {
        $prefix = 'SQLSTATE[' . $state . ']: Something: ' . $errno . ' ';
        $error = self::pdo($prefix . $said, [$state, $errno, $said]);
        self::assertSame($prefix . $clean, DriverMessage::of($error));
        self::assertEquals(['code' => $state, 'sqlState' => $state, 'errno' => $errno] + $names, ErrorDetails::of($error));

        // Laravel puts the query with its values after the driver's message. In MySQL's a name is between backticks
        $into = strtr('insert into "users" ("email", "n") values ', str_starts_with((string) $this->dataName(), 'MySQL') ? ['"' => '`'] : []);
        $query = new QueryError($error, $into . '(?, ?)', $prefix . $said . " (Connection: main, SQL: {$into}(ana@example.com, 7))");
        self::assertSame($prefix . $clean . " (Connection: main, Query: {$into}(?, ?))", DriverMessage::of($query));
    }

    public function testNoValueLeavesInTheErrorTheLogTheStackOrTheStep(): void
    {
        $said = "ERROR:  duplicate key value violates unique constraint \"users_email_key\"\nDETAIL:  Key (email)=(ana@example.com) already exists.";
        $pdo = self::pdo('SQLSTATE[23505]: Unique violation: 7 ' . $said, ['23505', 7, $said]);
        $query = new QueryError($pdo, 'insert into users (email) values (?)', $pdo->getMessage() . ' (Connection: pgsql, SQL: insert into users (email) values (ana@example.com))');
        $c = $this->client();
        $c->withUser('u1', static function () use ($c, $query): void {
            // Laravel logs the error's own message, with the error in the context
            $c->logAs('error', $query->getMessage(), ['error' => $query], 'monolog');
            $c->captureError(new \RuntimeException('could not save', 0, $query));
        });
        $c->flush();
        $sent = implode("\n", array_column($this->http->requests, 'body'));
        self::assertStringNotContainsString('ana@example.com', $sent);
        self::assertStringContainsString('users_email_key', $sent);
        $event = json_decode(explode("\n", (string) $this->http->to('/api/1/envelope/')[0]['body'])[2], true);
        self::assertSame(['error.sqlState' => '23505', 'error.constraint' => 'users_email_key'], array_intersect_key($event['extra'], ['error.sqlState' => 0, 'error.constraint' => 0]));
    }

    /** Laravel's own text goes whole (`DriverText`), and the one with a `?` for each value stays. */
    public function testTheQueryStaysWithoutTheValuesWrittenByHand(): void
    {
        $said = 'SQLSTATE[42703]: Undefined column: 7 ERROR:  column "nope" does not exist';
        $sql = "select nope from \"users\" where name = 'O'Hara' and age = ? and city = 'it''s Natal' and email = \"ana@example.com\"";
        $query = new QueryError(new \PDOException($said), $sql, $said . ' (Connection: pgsql, SQL: ' . str_replace('?', '7', $sql) . ')');
        $clean = $said . " (Connection: pgsql, Query: select nope from \"users\" where name = '[redacted]' and age = ? and city = '[redacted]' and email = \"[redacted]\")";
        $policy = new Redact([]);
        self::assertSame($clean, $policy->text(DriverMessage::of($query)));
        // and a step is hidden again when it leaves
        self::assertSame($clean, $policy->text($policy->text(DriverMessage::of($query))));
        $c = $this->client();
        $c->logAs('error', $query->getMessage(), ['error' => $query], 'monolog');
        $c->captureError($query);
        $c->flush();
        self::assertSame($clean, $this->http->items('/v1/logs')[0]['message']);
        $event = json_decode(explode("\n", (string) $this->http->to('/api/1/envelope/')[0]['body'])[2], true);
        self::assertSame($clean, end($event['exception']['values'])['value']);
    }

    /** The contract's Laravel statements, through what the app's own texts go through before the redaction. */
    public function testTheContractsLaravelStatements(): void
    {
        $laravel = array_filter(self::load('driver_text.json')['statements'], static fn (array $c): bool => str_contains($c['input'], 'SQL: ') && str_starts_with($c['input'], 'SQLSTATE[') && !str_contains($c['input'], '[SQL: '));
        self::assertCount(2, $laravel);
        foreach ($laravel as $case) {
            self::assertSame($case['expected'], (new Redact([]))->text(DriverMessage::text($case['input'])), $case['name']);
        }
    }

    public function testATextOfTheAppThatCarriesTheMessageLosesTheValuesToo(): void
    {
        $said = "SQLSTATE[23505]: Unique violation: 7 ERROR:  duplicate key value violates unique constraint \"users_email_key\"\nDETAIL:  Key (email)=(ana@example.com) already exists.";
        $laravel = $said . ' (Connection: pgsql, SQL: insert into users (email) values (ana@example.com))';
        $c = $this->client();
        // the two ways people write it: in the text, and in a field, without the error
        $c->error('could not save: ' . $laravel, ['why' => ['message' => $laravel]]);
        $c->captureError(new \DomainException('could not save: ' . $said), ['why' => $said]);
        $c->warn("PHP warning: pg_query(): Query failed: ERROR:  duplicate key value violates unique constraint \"users_email_key\"\nDETAIL:  Key (email)=(ana@example.com) already exists.");
        $c->flush();
        self::assertStringNotContainsString('ana@example.com', implode("\n", array_column($this->http->requests, 'body')));
        $logs = $this->http->items('/v1/logs');
        $clean = 'SQLSTATE[23505]: Unique violation: 7 ERROR:  duplicate key value violates unique constraint "users_email_key"';
        self::assertSame('could not save: ' . $clean . ' (Connection: pgsql, SQL: [redacted])', $logs[0]['message']);
        self::assertStringEndsWith('constraint "users_email_key"', $logs[1]['message']);
    }

    public function testADriverOfDoctrineThatIsNotPdo(): void
    {
        $error = new class ("ERROR:  duplicate key value violates unique constraint \"users_email_key\"\nDETAIL:  Key (email)=(ana@example.com) already exists.") extends \RuntimeException {
            public function getSQLState(): string
            {
                return '23505';
            }
        };
        $outside = new \RuntimeException('An exception occurred while executing a query: ' . $error->getMessage(), 7, $error);
        self::assertSame('An exception occurred while executing a query: ERROR:  duplicate key value violates unique constraint "users_email_key"', DriverMessage::of($outside));
        self::assertEquals(['code' => 7, 'sqlState' => '23505', 'constraint' => 'users_email_key'], ErrorDetails::of($outside));
    }

    /** With a Postgres at hand (`TEST_PG_DSN`, `TEST_PG_USER`, `TEST_PG_PASSWORD`), what it really writes. */
    public function testTheRealPostgres(): void
    {
        $dsn = getenv('TEST_PG_DSN');
        if (!is_string($dsn) || $dsn === '') {
            self::markTestSkipped('no TEST_PG_DSN');
        }
        $db = new \PDO($dsn, (string) getenv('TEST_PG_USER'), (string) getenv('TEST_PG_PASSWORD'), [\PDO::ATTR_ERRMODE => \PDO::ERRMODE_EXCEPTION]);
        $db->exec('create temporary table people (id int primary key, email text unique not null, age int check (age > 0))');
        $db->exec("insert into people values (1, 'ana@example.com', 3)");
        $cases = [
            ['23505', 'insert into people values (?, ?, ?)', [2, 'ana@example.com', 3]],
            ['23514', 'insert into people values (?, ?, ?)', [2, "x\nDETAIL: ana@example.com", -3]],
            ['23502', 'insert into people (id, age) values (?, ?)', [2, 771234]],
            ['22P02', 'select * from people where id = ?', ['ana@example.com']],
            ['22P02', 'select ?::uuid', ["a\"b\nana@example.com"]],
            ['22P02', "select '{\"a\": ana@example.com}'::json", []],
            ['22P02', "select '{ana@example.com'::int[]", []],
            ['22003', 'select ?::int', ['9977123499']],
            ['42601', "select 1 'ana@example.com'", []],
            ['42703', "select nope from people where email = 'ana@example.com'", []],
        ];
        foreach ($cases as [$state, $sql, $bindings]) {
            try {
                $db->prepare($sql)->execute($bindings);
                self::fail('it breaks: ' . $sql);
            } catch (\PDOException $e) {
                self::assertSame($state, ErrorDetails::of($e)['sqlState'] ?? null, $e->getMessage());
                self::assertStringStartsWith('SQLSTATE[' . $state . ']', DriverMessage::of($e));
                self::assertDoesNotMatchRegularExpression('/ana@|771234/', DriverMessage::of($e) . DriverMessage::text('failed: ' . $e->getMessage()) . json_encode(ErrorDetails::of($e)));
            }
        }
    }

    public function testAnErrorThatIsNotFromADriverKeepsItsMessage(): void
    {
        // what only a driver's own error loses stays; the sentences of any text go in the redaction (`DriverTextTest`)
        self::assertSame('bad colour: "red"', (new Redact())->text(DriverMessage::of(new \RuntimeException('bad colour: "red"'))));
    }

    public function testARealDriver(): void
    {
        $db = new \PDO('sqlite::memory:');
        $db->exec('create table users (email text unique)');
        $insert = $db->prepare('insert into users values (?)');
        $insert->execute(['ana@example.com']);
        try {
            $insert->execute(['ana@example.com']);
            self::fail('it is unique');
        } catch (\PDOException $e) {
            self::assertEquals(['code' => '23000', 'sqlState' => '23000', 'errno' => 19, 'table' => 'users', 'column' => 'email'], ErrorDetails::of($e));
        }
    }
}
