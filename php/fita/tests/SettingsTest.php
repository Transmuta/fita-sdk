<?php

declare(strict_types=1);

namespace FitaSh\Tests;

use FitaSh\Client;
use FitaSh\Tests\Support\Env;
use FitaSh\Tests\Support\FakeHttp;
use FitaSh\Tests\Support\Php;
use PHPUnit\Framework\TestCase;

/**
 * The `init` options that apply to every server SDK: the region, the batch, the sampling fraction, the service found, the
 * log level and the development environment.
 */
final class SettingsTest extends TestCase
{
    use Env;

    private const KEY = 'fita_br_sec_test1234567890';

    private FakeHttp $http;

    /** @var list<string> */
    private array $warnings = [];

    private float $clock = 1_800_000_000.0;

    /** @param array<string, mixed> $options */
    private function client(array $options = []): Client
    {
        $this->http = new FakeHttp();
        $client = new Client([
            'http' => $this->http,
            'writer' => function (string $line): void {
                $this->warnings[] = $line;
            },
            'now' => fn (): float => $this->clock,
            'sleep' => function (float $s): void {
                $this->clock += $s;
            },
            'mode' => 'cli',
        ]);
        $client->init($options + [
            'key' => self::KEY,
            'release' => 'abc123',
            'cache_dir' => $this->cacheDir,
            'flush_on_exit' => false,
            'php_errors' => false,
            'capture_uncaught' => false,
        ]);
        $this->clients[] = $client;

        return $client;
    }

    private function warned(string $text): bool
    {
        return str_contains(implode("\n", $this->warnings), $text);
    }

    public function testWithoutHostTheAddressIsTheKeysRegion(): void
    {
        $c = $this->client(['key' => 'fita_us_sec_test1234567890']);
        $c->info('hello');
        $c->flush();
        self::assertSame('https://in-us.fita.sh/v1/logs', $this->http->to('/v1/logs')[0]['url']);
        self::assertSame([], $this->warnings);
    }

    public function testARegionOtherThanTheKeysIsWarnedAndTheKeyWins(): void
    {
        $c = $this->client(['region' => 'de']);
        $c->info('hello');
        $c->flush();
        self::assertSame('https://in-br.fita.sh/v1/logs', $this->http->to('/v1/logs')[0]['url']);
        self::assertTrue($this->warned('the key belongs to the region br, not de: using the one from the key'));
        // only once, also in the next request (the same directory)
        $this->client(['region' => 'de']);
        self::assertCount(1, array_filter($this->warnings, static fn ($w) => str_contains($w, 'region')));
    }

    public function testTheSameRegionAsTheKeyIsQuietAndAnUnknownOneWarns(): void
    {
        $this->client(['region' => 'BR']);
        self::assertSame([], $this->warnings);
        putenv('FITA_REGION=xx');
        $this->client(['cache_dir' => false]);
        self::assertTrue($this->warned("the region 'xx' does not exist (br, us or de): using the one from the key, br."));
    }

    public function testTheBatchIsTheDefaultAndItsCeiling(): void
    {
        // within range: the batch goes out with 3 items, without waiting for the second
        $c = $this->client(['batch' => ['interval' => 60, 'max_items' => 3, 'max_bytes' => 64 * 1024]]);
        $c->info('1');
        $c->info('2');
        self::assertSame([], $this->http->to('/v1/logs'));
        $c->info('3');
        self::assertCount(3, $this->http->items('/v1/logs'));
        self::assertSame([], $this->warnings);
    }

    public function testABatchOutOfRangeBecomesTheLimitWithAWarning(): void
    {
        $c = $this->client(['batch' => ['interval' => 600, 'max_items' => 5000, 'max_bytes' => 50 * 1024 * 1024, 'x' => 1]]);
        self::assertTrue($this->warned('batch.interval 600 is outside 0.1 to 60, using 60'));
        self::assertTrue($this->warned('batch.max_items 5000 is outside 1 to 500, using 500'));
        self::assertTrue($this->warned('batch.max_bytes 52428800 is outside 1 to 1048576, using 1048576'));
        self::assertTrue($this->warned('batch.x does not exist'));
        // the interval became 60 s: at 59 s nothing was sent, at 60 s the batch goes out
        $c->info('1');
        $this->clock += 59;
        $c->info('2');
        self::assertSame([], $this->http->to('/v1/logs'));
        $this->clock += 1;
        $c->info('3');
        self::assertCount(3, $this->http->items('/v1/logs'));
    }

    public function testATooShortIntervalAndAWrongTypeWarn(): void
    {
        $this->client(['batch' => ['interval' => 0.001, 'max_items' => 'ten']]);
        self::assertTrue($this->warned('batch.interval 0.001 is outside 0.1 to 60, using 0.1'));
        self::assertTrue($this->warned('batch.max_items is not a number, using 500'));
    }

    public function testSampleRateFromInitAndTheEnvironmentWins(): void
    {
        self::assertNull($this->client(['cache_dir' => false])->resource()['sample_rate']);
        self::assertSame(0.25, $this->client(['sample_rate' => 0.25, 'cache_dir' => false])->resource()['sample_rate']);
        self::assertSame(1.0, $this->client(['sample_rate' => 7, 'cache_dir' => false])->resource()['sample_rate']);
        self::assertTrue($this->warned('sample_rate is outside 0 to 1: using 1.'));
        putenv('FITA_SAMPLE_RATE=0.5');
        self::assertSame(0.5, $this->client(['sample_rate' => 0.25, 'cache_dir' => false])->resource()['sample_rate']);
    }

    public function testServiceIsTheOptionThenOtelThenThePackageName(): void
    {
        putenv('OTEL_SERVICE_NAME=from-otel');
        self::assertSame('checkout', $this->client(['service' => 'checkout', 'cache_dir' => false])->resource()['service']);
        self::assertSame('from-otel', $this->client(['cache_dir' => false])->resource()['service']);
        putenv('FITA_SERVICE=from-environment');
        self::assertSame('from-environment', $this->client(['service' => 'checkout', 'cache_dir' => false])->resource()['service']);
        putenv('FITA_SERVICE');
        putenv('OTEL_SERVICE_NAME');
        // the root composer.json (here, the one from this package: fita-sh/fita)
        self::assertSame('fita', $this->client(['cache_dir' => false])->resource()['service']);
    }

    public function testLogLevelDependsOnTheEnvironmentAndAnUnknownOneWarns(): void
    {
        $c = $this->client(['env' => 'staging']);
        $c->debug('shows up outside production');
        $c->flush();
        self::assertCount(1, $this->http->items('/v1/logs'));

        $c = $this->client(['cache_dir' => false]);
        $c->debug('does not show up in production');
        $c->flush();
        self::assertSame([], $this->http->items('/v1/logs'));

        $c = $this->client(['log_level' => 'noise', 'env' => 'production', 'cache_dir' => false]);
        self::assertTrue($this->warned("log_level 'noise' does not exist (debug, info, warn or error): using the default for production, info."));
        $c->debug('left out');
        $c->info('sent');
        $c->flush();
        self::assertSame(['sent'], array_column($this->http->items('/v1/logs'), 'message'));
    }

    public function testDevelopmentWritesWhatItWouldSendAndSendsNothing(): void
    {
        $c = $this->client(['env' => 'development']);
        $c->info('only in the console', ['password' => 'must-not-leak']);
        $c->captureError(new \RuntimeException('dev error'));
        $c->track('purchased');
        self::assertTrue($c->ready(0.5) === false);
        self::assertTrue($c->flush());
        self::assertSame([], $this->http->requests);
        $out = implode("\n", $this->warnings);
        self::assertStringContainsString('(development, not sent) log', $out);
        self::assertStringContainsString('(development, not sent) error', $out);
        self::assertStringContainsString('(development, not sent) event', $out);
        // what shows up in the console has also gone through the redaction
        self::assertStringNotContainsString('must-not-leak', $out);
    }

    public function testAnUnknownOptionWarns(): void
    {
        $this->client(['sampleRate' => 0.1]);
        self::assertTrue($this->warned('unknown option in Fita::init, ignored: sampleRate'));
    }

    public function testABatchThatIsNotAnArrayAndALevelByItsOtherName(): void
    {
        $c = $this->client(['batch' => 'big', 'log_level' => 'WARNING']);
        self::assertTrue($this->warned('batch must be an array (interval, max_items, max_bytes): using the default.'));
        $c->info('left out');
        $c->warn('sent');
        $c->flush();
        self::assertSame(['sent'], array_column($this->http->items('/v1/logs'), 'message'));
    }

    public function testASampleRateThatIsNotANumberWarnsAndSendsAll(): void
    {
        foreach (['half', true, NAN] as $option) {
            self::assertSame(1.0, $this->client(['sample_rate' => $option, 'cache_dir' => false])->resource()['sample_rate']);
        }
        self::assertTrue($this->warned('sample_rate is not a number between 0 and 1: using 1.'));
    }

    public function testDisabledByTheCodeOrByTheEnvironmentItIsQuiet(): void
    {
        $this->client(['enabled' => false])->info('nothing');
        putenv('FITA_ENABLED=False');
        $c = $this->client();
        $c->info('nothing');
        self::assertTrue($c->close());
        self::assertSame([], $this->warnings);
        self::assertFileDoesNotExist((string) $this->cacheDir);
    }

    public function testAPhpThatDoesNotSpeakHttpsDoesNotTurnItOn(): void
    {
        $http = new FakeHttp();
        $http->reachable = false;
        $c = new Client(['http' => $http, 'mode' => 'cli', 'writer' => function (string $line): void {
            $this->warnings[] = $line;
        }]);
        $c->init(['key' => self::KEY, 'cache_dir' => false]);
        $c->info('nothing');
        $c->close();
        self::assertTrue($this->warned('PHP does not speak HTTPS: the SDK is off'));
        self::assertSame([], $http->requests);
    }

    public function testTheSkeletonOfAFrameworkIsNotTheNameOfTheService(): void
    {
        foreach (['laravel/laravel' => 'php', '__root__' => 'php', '' => 'php', 'acme/checkout' => 'checkout'] as $name => $service) {
            $process = proc_open([...Php::command(), __DIR__ . '/fixtures/root_package.php'], [1 => ['pipe', 'w']], $pipes, null, ['NAME' => (string) $name, 'PATH' => (string) getenv('PATH')]);
            self::assertIsResource($process);
            self::assertSame($service, stream_get_contents($pipes[1]), (string) $name);
            proc_close($process);
        }
    }

    public function testTheCommitOfTheHostingIsTheRelease(): void
    {
        putenv('RENDER_GIT_COMMIT=abc123');
        try {
            self::assertSame('abc123', $this->client(['cache_dir' => false])->resource()['release']);
            self::assertSame('v2', $this->client(['release' => 'v2', 'cache_dir' => false])->resource()['release']);
        } finally {
            putenv('RENDER_GIT_COMMIT');
        }
    }
}
