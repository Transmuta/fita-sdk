<?php

declare(strict_types=1);

namespace FitaSh\Tests;

use FitaSh\Client;
use FitaSh\Fita;
use FitaSh\Internal\Bridge;
use FitaSh\Internal\Http;
use FitaSh\Tests\Support\Env;
use FitaSh\Tests\Support\FakeHttp;
use PHPUnit\Framework\TestCase;

/**
 * The project's key does not show up in any dump of what can be reached from the public API: `var_dump`, `print_r`,
 * `var_export`, `serialize`, JSON and an error's backtrace with the arguments.
 */
final class SecretTest extends TestCase
{
    use Env;

    private const KEY = 'fita_br_sec_test1234567890';
    private const PART = 'test1234567890';

    private FakeHttp $http;

    /** @var list<mixed> what can be seen of the stack, from inside each call the SDK makes to the outside */
    private array $stacks = [];

    private function client(): Client
    {
        $this->http = new FakeHttp();
        $this->http->onRequest = fn () => $this->look();
        $client = new Client(['http' => $this->http, 'writer' => fn (string $line) => $this->look(), 'mode' => 'web']);
        $this->clients[] = $client;
        $client->init([
            'key' => self::KEY, 'host' => 'http://127.0.0.1:9', 'cache_dir' => $this->cacheDir, 'does_not_exist' => 1,
            'php_errors' => false, 'capture_uncaught' => false, 'flush_on_exit' => false,
            'before_send' => function (array $item): array {
                $this->look();

                return $item;
            },
        ]);

        return $client;
    }

    /** The stack right now, with only what belongs to the SDK (PHPUnit and the test itself do not matter). */
    private static function stack(): array
    {
        $frames = array_filter(debug_backtrace(), static fn (array $f): bool => str_starts_with($f['class'] ?? '', 'FitaSh\\') && !str_contains($f['class'], 'Tests'));

        return array_map(static fn (array $f): array => ['f' => $f['function'], 'args' => $f['args'] ?? [], 'object' => $f['object'] ?? null], $frames);
    }

    private function look(): void
    {
        $this->stacks[] = self::stack();
    }

    /** @return array<string, string> */
    private static function dumps(mixed $value): array
    {
        $out = [];
        foreach (['var_dump' => var_dump(...), 'print_r' => print_r(...), 'var_export' => var_export(...), 'debug_zval' => static fn ($v) => var_dump((array) $v)] as $name => $dump) {
            ob_start();
            try {
                @$dump($value);
            } catch (\Throwable) {
            }
            $out[$name] = (string) ob_get_clean();
        }
        try {
            $out['serialize'] = serialize($value);
        } catch (\Throwable) {
            // what cannot be serialized does not leak
        }
        $out['json'] = (string) json_encode($value, JSON_PARTIAL_OUTPUT_ON_ERROR);

        return $out;
    }

    private function clean(mixed $value, string $what): void
    {
        foreach (self::dumps($value) as $how => $text) {
            $at = strpos($text, self::PART);
            self::assertFalse($at, $what . ': ' . $how . ': …' . substr($text, max(0, (int) $at - 300), 340));
        }
    }

    public function testNoObjectFromThePublicApiShowsIt(): void
    {
        $c = $this->client();
        $c->info('hello');
        $c->metric('queue', 1);
        $c->captureError(new \RuntimeException('x'));
        $this->clean($c, 'the client');
        $this->clean(Bridge::$sink, 'the trace sink');
        $saved = (new \ReflectionClass(Fita::class))->getStaticProperties();
        $this->clean($saved, 'the Fita class');
        $this->clean((new \ReflectionObject($c))->getProperties(), 'the properties');
        $c->flush();
        $this->clean($c, 'after the send');
        // the client's dump summarizes the parts: each one is also looked at on its own
        $parts = get_object_vars((new \ReflectionProperty($c, 'core'))->getValue($c));
        self::assertNotSame([], $parts);
        foreach ($parts as $name => $part) {
            $this->clean($part, 'the part ' . $name);
        }
        // and it still goes in the header
        self::assertSame('Bearer ' . self::KEY, $this->http->to('/v1/logs')[0]['headers']['authorization']);
        self::assertStringContainsString('sentry_key=' . self::KEY, $this->http->to('/api/1/envelope/')[0]['headers']['x-sentry-auth']);
        $c->close();
        $this->clean($c, 'after close');
    }

    public function testNorTheStackWithTheArguments(): void
    {
        $before = ini_set('zend.exception_ignore_args', '0');
        try {
            $c = $this->client();
            $c->info('hello');
            $c->ready(1.0);
            $c->flush();
        } finally {
            ini_set('zend.exception_ignore_args', (string) $before);
        }
        self::assertGreaterThan(3, count($this->stacks), 'the warning from init, before_send, the rules and the send');
        foreach ($this->stacks as $i => $stack) {
            self::assertNotSame([], $stack);
            $this->clean($stack, 'the stack ' . $i);
        }
    }

    public function testNorTheErrorThatEscapesFromTheClassCall(): void
    {
        if (PHP_VERSION_ID < 80300) {
            // it is PHP: up to 8.2, an argument with a name that does not exist goes into the backtrace separately,
            // outside #[\SensitiveParameter], and only with zend.exception_ignore_args off, which is a dev setting
            self::markTestSkipped('PHP 8.2 shows an argument with a wrong name in the backtrace');
        }
        $before = ini_set('zend.exception_ignore_args', '0');
        try {
            // one argument too many, with another name: the error belongs to the app, and its backtrace is dumped whole
            Fita::init(choices: ['key' => self::KEY]);
            self::fail('PHP accepted an argument that does not exist');
        } catch (\Error $error) {
            $this->clean($error->getTrace()[0]['args'] ?? [], 'the backtrace');
            $frames = array_filter($error->getTrace(), static fn (array $f): bool => ($f['function'] ?? '') === '__callStatic');
            $this->clean(array_column($frames, 'args'), 'the backtrace of the call');
        } finally {
            ini_set('zend.exception_ignore_args', (string) $before);
        }
    }

    public function testTheRequestThatFailsDoesNotShowTheHeaders(): void
    {
        $http = new Http('stream');
        $headers = ['authorization' => new \SensitiveParameterValue('Bearer ' . self::KEY)];
        $warnings = [];
        set_error_handler(static function (int $n, string $m) use (&$warnings): bool {
            $warnings[] = [$m, self::stack()];

            return true;
        });
        try {
            self::assertSame(0, $http->request('POST', 'http://127.0.0.1:1/x', $headers, '[]', 1.0)['status']);
        } finally {
            restore_error_handler();
        }
        self::assertNotSame([], $warnings);
        $this->clean($warnings, 'the PHP warning');
    }
}
