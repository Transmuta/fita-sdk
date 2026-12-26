<?php

declare(strict_types=1);

namespace FitaSh\Tests;

use FitaSh\Client;
use FitaSh\Internal\Alerts;
use FitaSh\Internal\Bridge;
use FitaSh\Internal\Clock;
use FitaSh\Internal\Guard;
use FitaSh\Internal\TracingBridge;
use FitaSh\Tests\Support\FakeClient;
use PHPUnit\Framework\TestCase;

/**
 * What protects the app: the internal error that becomes a warning, the call inside a call, the signal in the middle of a
 * send, the faulty tracing package, and the process hooks, which leave the way they came.
 */
final class GuardTest extends TestCase
{
    use FakeClient;

    private function guard(): Guard
    {
        return new Guard(new Alerts(new Clock(fn (): float => $this->clock), function (string $line): void {
            $this->warnings[] = $line;
        }));
    }

    public function testAnInternalErrorIsAWarningOncePerMinuteAndTheAppGetsTheFallback(): void
    {
        $guard = $this->guard();
        $broken = static fn () => throw new \LogicException('fault in the SDK');
        self::assertSame('fallback', $guard->run('flag', 'fallback', $broken));
        self::assertSame('fallback', $guard->run('flag', 'fallback', $broken));
        self::assertSame(['[fita] internal error in flag, the app carries on: fault in the SDK'], $this->warnings);
        $this->clock += 61;
        $guard->run('flag', 'fallback', $broken);
        self::assertCount(2, $this->warnings);
        self::assertFalse($guard->inside(), 'the next call works');
        self::assertSame(1, $guard->run('flag', 0, static fn (): int => 1));
    }

    public function testAWriterThatThrowsDoesNotReachTheApp(): void
    {
        $c = new Client(['writer' => static fn () => throw new \RuntimeException('the app log broke')]);
        $c->init(['key' => 'wrong', 'cache_dir' => false]);
        self::assertTrue($c->close());
    }

    public function testASignalInTheMiddleOfACallWaitsForItToEnd(): void
    {
        $guard = $this->guard();
        $order = [];
        $signal = static function () use (&$order): void {
            $order[] = 'signal';
        };
        $guard->run('flush', null, static function () use ($guard, $signal, &$order): void {
            $guard->soon($signal);
            $order[] = 'end of the send';
        });
        self::assertSame(['end of the send', 'signal'], $order);
        $guard->soon($signal);
        self::assertSame(['end of the send', 'signal', 'signal'], $order, 'outside a call, right away');
        $guard->run('flush', null, static fn () => null);
        self::assertCount(3, $order, 'only once');
    }

    public function testTheSdkDoesNotCallItself(): void
    {
        $c = $this->client(['before_send' => function (array $item) use (&$c): array {
            $c->info('from inside before_send');
            self::assertSame('fallback', $c->variant('x', 'fallback'));

            return $item;
        }]);
        $c->info('from the app');
        $c->flush();
        self::assertSame(['from the app'], array_column($this->http->items('/v1/logs'), 'message'));
    }

    public function testInitIsOnceAndAfterCloseNothingIsSent(): void
    {
        $c = $this->client();
        $c->init(['service' => 'other']);
        self::assertTrue($this->warned('the first configuration stays in effect'));
        self::assertSame('shop', $c->resource()['service']);
        $c->close();
        self::assertNull(Bridge::$sink);
        $sent = count($this->http->requests);
        $c->info('late');
        $c->metric('queue', 1);
        $c->track('late');
        $c->pushSpans(['scopeSpans' => []]);
        self::assertNull($c->captureError(new \RuntimeException('late')));
        self::assertFalse($c->ready());
        self::assertTrue($c->flush());
        self::assertTrue($c->close());
        self::assertCount($sent, $this->http->requests);
        // a span that ends after close still goes through the configured redaction
        self::assertSame(['password' => '[redacted]', 'n' => 1], $c->cleanAttributes(['password' => 'x', 'n' => 1]));
        self::assertTrue($c->secretField('password'));
    }

    /** @param \Closure(string): void $on what happens on each call */
    private static function tracing(\Closure $on): TracingBridge
    {
        return new class ($on) implements TracingBridge {
            public function __construct(private readonly \Closure $on)
            {
            }

            public function current(): ?array
            {
                ($this->on)('current');

                return [str_repeat('a', 32), str_repeat('b', 16)];
            }

            public function onFlag(string $name, string $variant): void
            {
                ($this->on)('flag ' . $name . '=' . $variant);
            }

            public function onUser(string $id): void
            {
                ($this->on)('user ' . $id);
            }

            public function onError(mixed $error): void
            {
                ($this->on)('error ' . ($error instanceof \Throwable ? $error->getMessage() : $error));
            }

            public function span(string $name, callable $fn, array $attributes): mixed
            {
                return $fn();
            }

            public function suppress(callable $fn): mixed
            {
                ($this->on)('send');

                return $fn();
            }

            public function flush(bool $ending): void
            {
                ($this->on)($ending ? 'end' : 'deliver');
            }
        };
    }

    public function testTheTracingPackageHearsThePersonTheFlagAndTheErrorAndLinksTheLogs(): void
    {
        $heard = [];
        Bridge::$tracing = self::tracing(static function (string $what) use (&$heard): void {
            $heard[] = $what;
        });
        try {
            $c = $this->client();
            $c->ready();
            $c->setRequestUser(7);
            $c->flag('new-checkout', false);
            $c->identify(7, ['email' => 'ana@example.com']);
            $c->info('linked');
            $c->captureError(new \RuntimeException('broke'));
            $c->close();
        } finally {
            Bridge::$tracing = null;
        }
        foreach (['user 7', 'flag new-checkout=on', 'error broke', 'send', 'deliver', 'end'] as $what) {
            self::assertContains($what, $heard);
        }
        $log = $this->http->items('/v1/logs')[0];
        self::assertSame([str_repeat('a', 32), str_repeat('b', 16)], [$log['trace_id'], $log['span_id']]);
        $event = json_decode(explode("\n", (string) $this->http->to('/api/1/envelope/')[0]['body'])[2], true);
        self::assertSame(['trace_id' => str_repeat('a', 32), 'span_id' => str_repeat('b', 16)], $event['contexts']['trace']);
        self::assertSame(['id' => '7', 'email' => 'ana@example.com'], $event['user']);
        self::assertSame('on', $event['tags']['flag.new-checkout']);
    }

    public function testATracingPackageThatThrowsEverywhereChangesNothing(): void
    {
        Bridge::$tracing = self::tracing(static fn (string $what) => throw new \Error('fault in tracing'));
        try {
            $c = $this->client();
            $c->ready();
            self::assertSame('ok', $c->withUser('u1', static function () use ($c): string {
                self::assertTrue($c->flag('new-checkout', false));
                $c->info('carries on');
                $c->captureError(new \RuntimeException('x'));

                return 'ok';
            }));
            self::assertTrue($c->close());
        } finally {
            Bridge::$tracing = null;
        }
        self::assertSame(['carries on'], array_column($this->http->items('/v1/logs'), 'message'));
        self::assertCount(1, $this->http->to('/api/1/envelope/'));
        self::assertSame([], $this->warnings);
    }

    public function testTheHooksLeaveTheProcessAsItWas(): void
    {
        $mine = static fn (\Throwable $e) => null;
        $before = set_exception_handler($mine);
        $errors = set_error_handler(static fn (): bool => true);
        restore_error_handler();
        try {
            $c = $this->client(['php_errors' => true, 'capture_uncaught' => true, 'flush_on_exit' => true]);
            self::assertNotSame($mine, set_exception_handler($mine));
            restore_exception_handler();
            $c->close();
            self::assertSame($mine, set_exception_handler(null), 'the handler of the app comes back');
            $now = set_error_handler(static fn (): bool => true);
            restore_error_handler();
            self::assertSame($errors, $now);
            if (function_exists('pcntl_signal_get_handler')) {
                self::assertSame(SIG_DFL, pcntl_signal_get_handler(SIGTERM));
            }
        } finally {
            set_exception_handler($before);
        }
    }

    public function testAnotherHandlerOnTopStaysAndTheClosedSdkOnlyPassesAlong(): void
    {
        $before = set_exception_handler(null);
        $seen = [];
        set_error_handler(static function (int $no, string $message) use (&$seen): bool {
            $seen[] = $message;

            return true;
        });
        try {
            $c = $this->client(['php_errors' => true, 'capture_uncaught' => true]);
            $sdk = set_error_handler(static fn (): bool => true);
            $top = static fn (\Throwable $e) => null;
            set_exception_handler($top);
            $c->close();
            self::assertSame($top, set_exception_handler(null), 'the handler the app put on top stays');
            // the app kept the SDK's handler and still calls it: it just passes things along to the earlier one
            self::assertIsCallable($sdk);
            self::assertTrue($sdk(E_USER_WARNING, 'after close'));
            self::assertSame(['after close'], $seen);
            self::assertSame([], $this->http->items('/v1/logs'));
            restore_error_handler();
            restore_error_handler();
        } finally {
            restore_error_handler();
            set_exception_handler($before);
        }
    }

    public function testTheAppsSignalHandlerIsNotTouched(): void
    {
        if (!function_exists('pcntl_signal_get_handler')) {
            self::markTestSkipped('no pcntl extension');
        }
        $mine = static fn () => null;
        pcntl_signal(SIGTERM, $mine);
        try {
            $c = $this->client(['flush_on_exit' => true]);
            self::assertSame($mine, pcntl_signal_get_handler(SIGTERM));
            $c->close();
            self::assertSame($mine, pcntl_signal_get_handler(SIGTERM));
        } finally {
            pcntl_signal(SIGTERM, SIG_DFL);
        }
    }

    public function testEachPhpWarningGoesWithItsLevel(): void
    {
        set_error_handler(static fn (): bool => true);
        $level = error_reporting(E_ALL);
        try {
            $c = $this->client(['php_errors' => true, 'log_level' => 'debug']);
            trigger_error('old', E_USER_DEPRECATED);
            trigger_error('careful', E_USER_WARNING);
            $handler = set_error_handler(static fn (): bool => true);
            restore_error_handler();
            self::assertIsCallable($handler);
            $handler(E_RECOVERABLE_ERROR, 'serious', 'a.php', 3);
            $handler(E_DEPRECATED, 'from PHP itself', 'a.php', 4);
            $c->close();
        } finally {
            error_reporting($level);
            restore_error_handler();
        }
        self::assertSame(
            [['debug', 'E_USER_DEPRECATED'], ['warn', 'E_USER_WARNING'], ['error', 'E_RECOVERABLE_ERROR'], ['debug', 'E_DEPRECATED']],
            array_map(static fn (array $l): array => [$l['level'], $l['php_error']], $this->http->items('/v1/logs')),
        );
    }
}
