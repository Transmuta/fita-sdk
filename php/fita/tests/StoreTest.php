<?php

declare(strict_types=1);

namespace FitaSh\Tests;

use FitaSh\Internal\FakeApcu;
use FitaSh\Internal\Store;
use FitaSh\Tests\Support\FakeClient;
use FitaSh\Tests\Support\Php;
use PHPUnit\Framework\Attributes\Before;
use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;

/**
 * What is kept between requests: through the file, through APCu and only within this request, with the same answer, and
 * the directory that can only be used if it belongs to the user.
 */
final class StoreTest extends TestCase
{
    use FakeClient;

    public static function setUpBeforeClass(): void
    {
        require_once __DIR__ . '/Support/apcu.php';
    }

    #[Before]
    protected function emptyApcu(): void
    {
        FakeApcu::$entries = [];
    }

    /** @return iterable<string, array{string}> */
    public static function ways(): iterable
    {
        yield 'file' => ['file'];
        yield 'APCu' => ['apcu'];
        yield 'only in this request' => ['memory'];
    }

    private function store(string $way, string $scope = 'x'): Store
    {
        return new Store($scope, $way === 'file' ? $this->cacheDir : false, $way === 'apcu');
    }

    #[DataProvider('ways')]
    public function testWhatWasSavedComesBackUntilItExpires(string $way): void
    {
        $store = $this->store($way);
        self::assertNull($store->read('rules'));
        $store->write('rules', ['a' => [1, 'ç']], 60); // the ç, for a character of more than one byte
        self::assertSame(['a' => [1, 'ç']], $store->read('rules'));
        $store->write('rules', ['a' => 2], -1);
        self::assertNull($store->read('rules'), 'expired');
        if ($way !== 'memory') {
            $store->write('rules', ['a' => 3], 60);
            self::assertSame(['a' => 3], $this->store($way)->read('rules'), 'the next request reads it');
            self::assertNull($this->store($way, 'another project')->read('rules'));
        }
    }

    #[DataProvider('ways')]
    public function testOnceIsOnceAlsoInTheNextRequest(string $way): void
    {
        $store = $this->store($way);
        self::assertTrue($store->once('exp:a', 60));
        self::assertFalse($store->once('exp:a', 60));
        self::assertTrue($store->once('exp:b', 60));
        $store->persist();
        self::assertSame($way === 'memory', $this->store($way)->once('exp:a', 60));
    }

    /**
     * The wait for the turn to write is short on purpose (Store::persist), so a slow machine may lose a mark or two.
     * Without the turn, every round loses some.
     */
    public function testNoRequestErasesTheMarkOfAnother(): void
    {
        $repeated = [];
        for ($round = 0; $round < 5 && !in_array(0, $repeated, true); $round++) {
            $repeated[] = $this->marksLostBySixProcesses('round-' . $round);
        }
        self::assertContains(0, $repeated, 'the marks lost in each round');
    }

    private function marksLostBySixProcesses(string $project): int
    {
        $code = 'require $argv[1]; for ($i = 0; $i < 20; $i++) { $s = new FitaSh\\Internal\\Store($argv[4], $argv[2], false); $s->once("exp:" . $argv[3] . "-" . $i, 60); $s->persist(); }';
        $running = [];
        for ($p = 0; $p < 6; $p++) {
            $running[] = proc_open([...Php::command(), '-r', $code, __DIR__ . '/../vendor/autoload.php', $this->cacheDir, (string) $p, $project], [], $pipes);
        }
        foreach ($running as $process) {
            self::assertIsResource($process);
            proc_close($process);
        }
        $store = $this->store('file', $project);
        $repeated = 0;
        for ($p = 0; $p < 6; $p++) {
            for ($i = 0; $i < 20; $i++) {
                $repeated += (int) $store->once('exp:' . $p . '-' . $i, 60);
            }
        }

        return $repeated;
    }

    #[DataProvider('ways')]
    public function testOnlyOneHoldsTheLock(string $way): void
    {
        $store = $this->store($way);
        self::assertTrue($store->lock('rules'));
        // without shared memory, there is nobody to compete with
        self::assertSame($way === 'memory', $this->store($way)->lock('rules'));
        $store->unlock('rules');
        self::assertTrue($this->store($way)->lock('rules'));
    }

    public function testTheMarksHaveACeilingAndTheOldestGoFirst(): void
    {
        $store = $this->store('file');
        for ($i = 0; $i < 10050; $i++) {
            $store->once('exp:' . $i, 1000 + $i);
        }
        $store->persist();
        $next = $this->store('file');
        self::assertTrue($next->once('exp:0', 60));
        self::assertFalse($next->once('exp:10049', 60));
        self::assertFalse($next->once('exp:60', 60));
    }

    public function testAnUnreadableFileIsAsIfItWereNotThere(): void
    {
        $store = $this->store('file');
        $store->write('rules', ['a' => 1], 60);
        $file = (glob($this->cacheDir . '/rules-*.json') ?: [])[0];
        foreach (['', 'junk', '{"until":"yesterday","data":[]}', '{"until":9999999999,"data":7}'] as $junk) {
            file_put_contents($file, $junk);
            self::assertNull($store->read('rules'), $junk);
        }
    }

    public function testAFolderThatIsNotAFolderOrIsALinkIsRefused(): void
    {
        $real = $this->cacheDir . '-real';
        mkdir($real, 0700);
        symlink($real, (string) $this->cacheDir);
        try {
            $linked = new Store('x', $this->cacheDir, false);
            self::assertNull($linked->dir());
            self::assertSame('the SDK directory is not a directory', $linked->problem);
            self::assertSame(['.', '..'], scandir($real), 'nothing is written where the link points');
        } finally {
            unlink((string) $this->cacheDir);
            rmdir($real);
        }
        file_put_contents((string) $this->cacheDir, 'a file');
        self::assertNull((new Store('x', $this->cacheDir, false))->dir());
        // and the SDK carries on, without keeping anything between requests
        $c = $this->client();
        self::assertTrue($this->warned('the SDK directory is not a directory'));
        $c->info('carries on');
        $c->close();
        self::assertSame(['carries on'], array_column($this->http->items('/v1/logs'), 'message'));
        unlink((string) $this->cacheDir);
    }

    public function testAFolderWithoutWritingIsRefused(): void
    {
        if (function_exists('posix_geteuid') && posix_geteuid() === 0) {
            self::markTestSkipped('root writes to any directory');
        }
        mkdir((string) $this->cacheDir, 0500);
        $store = new Store('x', $this->cacheDir, false);
        self::assertSame('the SDK directory is not writable', $store->problem);
        chmod((string) $this->cacheDir, 0700);
    }
}
