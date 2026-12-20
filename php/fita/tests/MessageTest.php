<?php

declare(strict_types=1);

namespace FitaSh\Tests;

use FitaSh\Client;
use FitaSh\Monolog\Handler;
use FitaSh\Psr3Logger;
use FitaSh\Tests\Support\Env;
use FitaSh\Tests\Support\FakeHttp;
use FitaSh\Tests\Support\Php;
use Monolog\Level;
use Monolog\Logger;
use Monolog\Processor\PsrLogMessageProcessor;
use PHPUnit\Framework\TestCase;

/**
 * A message built from a template does not carry the value of a field with a secret name, wherever it comes from: PSR-3's
 * `{password}`, Monolog's `PsrLogMessageProcessor` (the real one, from require-dev) or the text the app itself built. And
 * the Monolog handler, in one line.
 */
final class MessageTest extends TestCase
{
    use Env;

    private const KEY = 'fita_br_sec_test1234567890';

    private FakeHttp $http;

    /** @param array<string, mixed> $options */
    private function client(array $options = []): Client
    {
        $this->http = new FakeHttp();
        $client = new Client(['http' => $this->http, 'writer' => static fn () => null, 'mode' => 'cli']);
        $client->init($options + [
            'key' => self::KEY,
            'host' => 'http://127.0.0.1:9',
            'cache_dir' => false,
            'flush_on_exit' => false,
            'php_errors' => false,
            'capture_uncaught' => false,
        ]);
        $this->clients[] = $client;

        return $client;
    }

    /** @return list<array<string, mixed>> */
    private function logs(Client $c): array
    {
        $c->flush();

        return $this->http->items('/v1/logs');
    }

    public function testPsr3PlaceholderOfASecretFieldIsRedacted(): void
    {
        $c = $this->client();
        $log = new Psr3Logger('auth', $c);
        $log->info('login of {username} with {password} and {api_key}, order {order}', [
            'username' => 'ana', 'password' => 'x', 'api_key' => 'a-real-key', 'order' => 7,
        ]);
        $got = $this->logs($c)[0];
        self::assertSame('login of ana with [redacted] and [redacted], order 7', $got['message']);
        self::assertSame(['[redacted]', '[redacted]'], [$got['password'], $got['api_key']]);
        self::assertStringNotContainsString('a-real-key', (string) json_encode($this->http->requests));
    }

    public function testMonologPsrProcessorDoesNotLeakTheValueIntoTheMessage(): void
    {
        $c = $this->client();
        $logger = new Logger('app');
        $logger->pushProcessor(new PsrLogMessageProcessor());
        $logger->pushHandler((new Handler())->useClient($c));
        $logger->info('login {password} of {username}', ['password' => 'hunter2-secret', 'username' => 'ana']);
        // the processor writes the array as JSON: the secret inside it is not sent either
        $logger->warning('data {data}', ['data' => ['name' => 'Ana', 'password' => 'p@ss/word"1', 'token' => 'abc']]);
        // and a short number is only hidden where it stands alone
        $logger->info('pin {pin} in order 1234', ['pin' => 1234, 'order' => 1234]);
        $logs = $this->logs($c);
        self::assertSame('login [redacted] of ana', $logs[0]['message']);
        self::assertSame('warn', $logs[1]['level']);
        self::assertStringNotContainsString('p@ss', $logs[1]['message']);
        self::assertStringNotContainsString('"abc"', $logs[1]['message']);
        self::assertStringContainsString('"name":"Ana"', $logs[1]['message']);
        // pin is not a secret name: it stays
        self::assertSame('pin 1234 in order 1234', $logs[2]['message']);
        self::assertStringNotContainsString('hunter2', (string) json_encode($this->http->requests));
    }

    public function testShortSecretsOnlyWhereTheyStandAlone(): void
    {
        $c = $this->client();
        $c->info('token=7 and order 17 with csrf ab1', ['token' => 7, 'csrf' => 'ab1']);
        self::assertSame('token=[redacted] and order 17 with csrf [redacted]', $this->logs($c)[0]['message']);
    }

    public function testTheMessageTheAppBuiltIsScrubbedToo(): void
    {
        $c = $this->client();
        $c->info("login with password s3cr3t-strong", ['password' => 's3cr3t-strong']);
        $c->info('customer {cpf}', ['cpf' => 'any-free-text']);
        $logs = $this->logs($c);
        self::assertSame('login with password [redacted]', $logs[0]['message']);
        self::assertSame('customer {cpf}', $logs[1]['message'], 'without a processor, the template stays as it came');
    }

    public function testAllowLetsAFieldOfTheSecondLayerThrough(): void
    {
        $c = $this->client(['redact' => ['allow' => ['discard']]]);
        $log = new Psr3Logger(null, $c);
        $log->info('discard {discard} with {card}', ['discard' => 'yes', 'card' => 'visa-ending-1']);
        $got = $this->logs($c)[0];
        self::assertSame('discard yes with [redacted]', $got['message']);
        self::assertSame('yes', $got['discard']);
    }

    public function testMonologHandlerLevelsChannelExtraAndException(): void
    {
        $c = $this->client(['log_level' => 'debug']);
        $logger = new Logger('payments');
        $logger->pushProcessor(static function ($record) {
            $record->extra['request_id'] = 'r-1';

            return $record;
        });
        $logger->pushHandler((new Handler(Level::Debug))->useClient($c));
        $logger->debug('d');
        $logger->notice('n');
        $logger->critical('c', ['exception' => new \RuntimeException('broke')]);
        $logs = $this->logs($c);
        self::assertSame(['debug', 'info', 'error'], array_column($logs, 'level'));
        self::assertSame(['payments', 'r-1'], [$logs[0]['logger'], $logs[0]['request_id']]);
        self::assertSame(['RuntimeException', 'broke'], [$logs[2]['error']['name'], $logs[2]['error']['message']]);
    }

    /** Outside a framework, one line: the handler uses the client from `Fita::init`. */
    public function testOneLineOutsideAFramework(): void
    {
        $script = <<<'PHP'
            <?php
            require getenv('AUTOLOAD');
            \FitaSh\Fita::init(['cache_dir' => false]);
            $logger = new \Monolog\Logger('slim');
            $logger->pushHandler(new \FitaSh\Monolog\Handler());
            $logger->info('through Monolog', ['order' => 7, 'token' => 'must-not-leak']);
            PHP;
        $file = (string) tempnam(sys_get_temp_dir(), 'fita-monolog');
        file_put_contents($file, $script);
        $ingest = new Support\Ingest();
        try {
            $process = proc_open(
                [...Php::command(), $file],
                [0 => ['file', '/dev/null', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']],
                $pipes,
                null,
                ['AUTOLOAD' => dirname(__DIR__) . '/vendor/autoload.php', 'FITA_KEY' => self::KEY, 'FITA_HOST' => $ingest->url, 'PATH' => (string) getenv('PATH')],
            );
            $err = stream_get_contents($pipes[2]);
            self::assertSame(0, proc_close($process), (string) $err);
            $logs = [];
            foreach ($ingest->requests('/v1/logs') as $r) {
                array_push($logs, ...json_decode($r['body'], true));
            }
            self::assertSame(['through Monolog', 7, '[redacted]', 'slim'], [$logs[0]['message'], $logs[0]['order'], $logs[0]['token'], $logs[0]['logger']]);
        } finally {
            @unlink($file);
        }
    }
}
