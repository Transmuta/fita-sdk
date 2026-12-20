<?php

declare(strict_types=1);

namespace FitaSh\Tests;

use FitaSh\Client;
use FitaSh\Tests\Support\Env;
use FitaSh\Tests\Support\FakeHttp;
use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;

/**
 * The client fits in a dump: a `var_export`, a `dd()` or a framework's error page write everything it reaches, and each
 * part that points to another writes it again. With too many references, a 40 KB dump becomes megabytes, and takes the
 * app down by memory.
 */
final class DumpTest extends TestCase
{
    use Env;

    /** What `before_send` reaches, with a size and a mark to count how many times it comes out. */
    private const MARK = 'the whole app on the other side of before_send';

    /** @return iterable<string, array{\Closure(mixed): mixed}> */
    public static function ways(): iterable
    {
        yield 'var_dump' => [var_dump(...)];
        yield 'print_r' => [print_r(...)];
        yield 'var_export' => [var_export(...)];
        yield 'var_dump of the array' => [static fn (object $c) => var_dump((array) $c)];
        yield 'var_export of the array' => [static fn (object $c) => var_export((array) $c)];
    }

    private function busy(): Client
    {
        $app = new \ArrayObject([self::MARK]);
        // nothing here points to the test: a dump that reached it would measure PHPUnit
        $c = new Client(['http' => new FakeHttp(), 'writer' => static fn () => null, 'mode' => 'web']);
        $c->init([
            'key' => 'fita_br_sec_test1234567890', 'host' => 'http://127.0.0.1:9', 'cache_dir' => $this->cacheDir,
            'php_errors' => false, 'capture_uncaught' => false, 'flush_on_exit' => false,
            'before_send' => static function (array $item) use ($app): array {
                return count($app) > 0 ? $item : [];
            },
        ]);
        $this->clients[] = $c;
        $c->ready();
        $c->setRequestUser(7);
        $c->flag('new-checkout', false);
        $c->metric('queue', 1);
        $c->info('a line');
        $c->captureError(new \RuntimeException('broke'));

        return $c;
    }

    private static function dump(\Closure $way, mixed $value): string
    {
        ob_start();
        try {
            $way($value);
        } finally {
            $out = (string) ob_get_clean();
        }

        return $out;
    }

    /** @param \Closure(mixed): mixed $way */
    #[DataProvider('ways')]
    public function testTheClientFitsInADump(\Closure $way): void
    {
        $client = $this->busy();
        $circular = false;
        set_error_handler(static function (int $no, string $message) use (&$circular): bool {
            $circular = $circular || str_contains($message, 'circular');

            return true;
        });
        $level = error_reporting(E_ALL);
        try {
            $text = self::dump($way, $client);
        } finally {
            error_reporting($level);
            restore_error_handler();
        }
        self::assertFalse($circular, 'no part points back to the client');
        self::assertGreaterThan(1000, strlen($text));
        self::assertLessThan(100 * 1024, strlen($text));
        self::assertLessThanOrEqual(2, substr_count($text, self::MARK));
    }

    /** An error's backtrace brings the parts on their own, without the summary the client has. */
    public function testNorDoesAnyPartAloneExplode(): void
    {
        $core = (new \ReflectionProperty(Client::class, 'core'))->getValue($this->busy());
        self::assertIsObject($core);
        $parts = get_object_vars($core);
        self::assertArrayHasKey('flusher', $parts);
        foreach ((array) $parts['flusher'] as $key => $part) {
            $parts[$key] = $part;
        }
        foreach ($parts as $name => $part) {
            foreach ([var_dump(...), print_r(...), var_export(...)] as $way) {
                $text = self::dump($way, $part);
                self::assertLessThan(100 * 1024, strlen($text), $name);
                self::assertLessThanOrEqual(2, substr_count($text, self::MARK), $name);
            }
        }
    }
}
