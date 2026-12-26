<?php

declare(strict_types=1);

namespace FitaSh\Tests;

use FitaSh\Internal\Errors;
use FitaSh\Internal\Metrics;
use FitaSh\Internal\Redact;
use FitaSh\Psr3Logger;
use FitaSh\Tests\Support\FakeClient;
use PHPUnit\Framework\TestCase;

enum Color: string
{
    case Blue = 'blue';
}

enum Phase
{
    case Start;
}

/** The values the app puts in a field, of every PHP type, and the ones that refuse to be read. */
final class ValuesTest extends TestCase
{
    use FakeClient;

    private static function secret(string $value): \Stringable
    {
        return new class ($value) implements \Stringable {
            public function __construct(private readonly string $value)
            {
            }

            public function __toString(): string
            {
                return $this->value;
            }
        };
    }

    private static function json(mixed $value): \JsonSerializable
    {
        return new class ($value) implements \JsonSerializable {
            public function __construct(private readonly mixed $value)
            {
            }

            public function jsonSerialize(): mixed
            {
                return $this->value instanceof \Closure ? ($this->value)() : $this->value;
            }
        };
    }

    private static function unreadable(): \Stringable
    {
        return new class () implements \Stringable {
            public function __toString(): string
            {
                throw new \RuntimeException('unreadable');
            }
        };
    }

    public function testEachTypeBecomesWhatFitaReads(): void
    {
        $many = (static function (): \Generator {
            for ($i = 0; $i < 1000; $i++) {
                yield $i => $i;
            }
        })();
        $closed = fopen('php://memory', 'r');
        self::assertIsResource($closed);
        fclose($closed);
        $fields = [
            'date' => new \DateTimeImmutable('2026-12-18 10:00:00.5', new \DateTimeZone('America/Sao_Paulo')),
            'color' => Color::Blue,
            'phase' => Phase::Start,
            'json' => self::json(['password' => 'must-not-leak', 'n' => 1]),
            'text' => self::secret('cpf 529.982.247-25'),
            'list' => new \ArrayIterator(['a' => 1, 'token' => 'must-not-leak']),
            'resource' => $closed,
            'bad' => self::unreadable(),
            'bad json' => self::json(static fn () => throw new \RuntimeException('unreadable')),
            '' => 'no name',
        ];
        $out = json_decode(Errors::json((new Redact())->cleanFields($fields + ['many' => $many])), true);
        self::assertSame([
            'date' => '2026-12-18T13:00:00.500Z', 'color' => 'blue', 'phase' => 'Start', 'json' => ['password' => '[redacted]', 'n' => 1],
            'text' => 'cpf [redacted]', 'list' => ['a' => 1, 'token' => '[redacted]'], 'resource' => '[resource]',
            'bad' => '[unreadable]', 'bad json' => '[unreadable]', '_' => 'no name',
        ], array_diff_key($out, ['many' => 0]));
        self::assertCount(Redact::MAX_ITEMS, $out['many'], 'an endless generator does not hang the app');
    }

    public function testALongTextIsCutWithoutBreakingACharacter(): void
    {
        $max = Redact::MAX_STRING; // the cap counts characters: the ç takes two bytes
        self::assertSame(str_repeat('ç', $max), Redact::cut(str_repeat('ç', $max)));
        self::assertSame(str_repeat('ç', $max) . '…', Redact::cut(str_repeat('ç', $max + 1)));
        // what is not UTF-8 is cut at the bytes, and the JSON repairs it
        self::assertSame(str_repeat("\xff", $max) . '…', Redact::cut(str_repeat("\xff", $max + 9)));
    }

    public function testTheMessageLosesTheSecretHoweverTheFieldHoldsIt(): void
    {
        $policy = new Redact();
        $fields = [
            'password' => self::secret('value-one'),
            'auth' => self::json(['token' => 'value-two']),
            'object' => (object) ['credential' => ['x' => 'value-three']],
            'pin' => ['password' => 4321],
            'api_key' => self::json('value-four'),
            'cookie' => self::unreadable(),
            'secret' => self::json(static fn () => throw new \RuntimeException('unreadable')),
            'token' => static fn () => 'a function',
            'order' => 'free-value',
        ];
        self::assertSame(
            '[redacted] [redacted] [redacted] [redacted] [redacted] free-value',
            $policy->scrubMessage('value-one value-two value-three 4321 value-four free-value', $fields),
        );
    }

    public function testARedactOptionWithTheWrongShapeIsIgnored(): void
    {
        $policy = new Redact(['fields' => ['--', ['regex' => '/(/'], 7, 'nickname'], 'allow' => [7, '', 'cpf', 'senha']]);
        self::assertTrue($policy->isSecretName('Nickname'));
        self::assertFalse($policy->isSecretName('cpf'));
        self::assertFalse($policy->isSecretName('senha'));
        self::assertSame(['senha'], $policy->released);
        self::assertFalse($policy->isSecretName('name'));
    }

    public function testTheStackAndTheChainHaveACeiling(): void
    {
        $deep = static function (int $n) use (&$deep): \Throwable {
            return $n === 0 ? new \RuntimeException('at the bottom') : $deep($n - 1);
        };
        $error = $deep(80);
        self::assertCount(Errors::MAX_FRAMES, Errors::frames($error));
        self::assertSame(__FILE__, Errors::frames($error)[Errors::MAX_FRAMES - 1]['filename'], 'the ones closest to the error stay');
        self::assertCount(Errors::MAX_FRAMES + 2, explode("\n", Errors::stackText($error)));
        $chain = null;
        for ($i = 0; $i < 9; $i++) {
            $chain = new \LogicException('cause ' . $i, 0, $chain);
        }
        self::assertSame(['cause 4', 'cause 5', 'cause 6', 'cause 7', 'cause 8'], array_column(Errors::exceptionValues($chain), 'value'));
    }

    public function testAnErrorThatIsNotAnExceptionAndOneWithANamespace(): void
    {
        self::assertSame([['type' => 'Error', 'value' => 'text of the object']], Errors::exceptionValues(self::secret('text of the object')));
        self::assertStringContainsString('Stringable@anonymous', Errors::exceptionValues(self::unreadable())[0]['value']);
        $value = Errors::exceptionValues(new \PHPUnit\Framework\AssertionFailedError('x'))[0];
        self::assertSame(['AssertionFailedError', 'PHPUnit\Framework'], [$value['type'], $value['module']]);
        // a function called by PHP itself has no file
        try {
            array_map(static fn (int $n) => throw new \RuntimeException('from inside'), [1]);
        } catch (\RuntimeException $error) {
            self::assertStringContainsString('[internal function]', Errors::stackText($error));
        }
    }

    public function testEveryPsr3LevelBecomesOneOfFita(): void
    {
        $c = $this->client(['log_level' => 'debug']);
        $log = new Psr3Logger('channel', $c);
        foreach (['emergency', 'alert', 'critical', 'error', 'warning', 'notice', 'info', 'debug'] as $level) {
            $log->{$level}($level);
        }
        $log->log('warn', 'the {list} and the {missing} stay', ['list' => [1]]);
        $log->log(new \stdClass(), ['not even text']);
        $log->info('{bad}', ['bad' => self::unreadable()]);
        $c->flush();
        self::assertSame(
            [
                ['error', 'emergency'], ['error', 'alert'], ['error', 'critical'], ['error', 'error'], ['warn', 'warning'], ['info', 'notice'],
                ['info', 'info'], ['debug', 'debug'], ['warn', 'the {list} and the {missing} stay'], ['info', ''],
            ],
            array_map(static fn (array $l): array => [$l['level'], $l['message']], $this->http->items('/v1/logs')),
            'what cannot be read does not take the app down',
        );
    }

    public function testTheKnownSeriesAreForgottenAfterADay(): void
    {
        $warnings = [];
        $metrics = new Metrics(static function (string $topic) use (&$warnings): void {
            $warnings[] = $topic;
        }, 0.0, ['series_per_metric' => 1]);
        $add = static fn (string $v) => $metrics->add(['logins', [['shop', $v]], 1.0, 'counter', null]);
        $add('a');
        $add('b');
        self::assertSame(['metric:series:logins'], $warnings);
        $metrics->drain(86399.0);
        $add('b');
        self::assertSame([['otel.metric.overflow', 'true']], $metrics->drain(86400.0)[0]['labels']);
        $add('b');
        self::assertSame([['shop', 'b']], $metrics->drain(86460.0)[0]['labels']);
    }

    public function testNoValueMakesThePhpWarnTheAppFromInsideTheSdk(): void
    {
        $c = $this->client(['metrics' => 'app']);
        // Laravel's handler: every warning becomes a thrown error (PHPUnit lowers error_reporting)
        $level = error_reporting(E_ALL);
        set_error_handler(static fn (int $no, string $message) => (error_reporting() & $no) !== 0 ? throw new \ErrorException($message) : false);
        try {
            $c->info('no value NAN', ['password' => NAN]);
            $c->info("broken \xff here", ['password' => "\xff"]);
            (new Psr3Logger('channel', $c))->info('got {count}', ['count' => NAN]);
            $c->metric('queue', 1, ['count' => NAN]);
            $c->flush();
        } finally {
            restore_error_handler();
            error_reporting($level);
        }
        self::assertSame([], $this->warnings);
        self::assertSame(['no value [redacted]', 'broken [redacted] here', 'got NAN'], array_column($this->http->items('/v1/logs'), 'message'));
        self::assertCount(1, $this->http->to('/v1/metrics'));
    }
}
