<?php

declare(strict_types=1);

namespace FitaSh\Tests;

use FitaSh\Client;
use FitaSh\Fita;
use FitaSh\Psr3Logger;
use FitaSh\Tests\Support\Env;
use FitaSh\Tests\Support\FakeHttp;
use PHPUnit\Framework\TestCase;

final class ClientTest extends TestCase
{
    use Env;

    private const KEY = 'fita_br_sec_test1234567890';

    private FakeHttp $http;

    /** @var list<string> */
    private array $warnings = [];

    private float $clock = 1_800_000_000.0;

    /** @var list<float> */
    private array $slept = [];

    /**
     * A client with the fake HTTP, the test's clock and the warnings kept.
     *
     * @param array<string, mixed> $options
     */
    private function client(array $options = [], string $mode = 'cli', ?FakeHttp $http = null): Client
    {
        $this->http = $http ?? ($this->http ?? new FakeHttp());
        $client = new Client([
            'http' => $this->http,
            'writer' => function (string $line): void {
                $this->warnings[] = $line;
            },
            'now' => fn (): float => $this->clock,
            'sleep' => function (float $s): void {
                $this->slept[] = $s;
                $this->clock += $s;
            },
            'mode' => $mode,
        ]);
        $client->init($options + [
            'key' => self::KEY,
            'host' => 'http://127.0.0.1:9',
            'cache_dir' => $this->cacheDir,
            'flush_on_exit' => false,
            'php_errors' => false,
            'capture_uncaught' => false,
        ]);
        $this->clients[] = $client;

        return $client;
    }

    public function testWithoutKeyItDoesNotStartAndWarnsOnce(): void
    {
        $c = $this->client(['key' => null]);
        $c->info('nothing');
        $c->captureError(new \RuntimeException('x'));
        self::assertTrue($c->flush());
        self::assertSame([], $this->http->requests);
        self::assertCount(1, $this->warnings);
        self::assertStringContainsString('no key', $this->warnings[0]);
        // the next request (another client, the same directory) does not repeat the warning within the minute
        $this->client(['key' => null]);
        self::assertCount(1, $this->warnings);
    }

    public function testApiKeyAndRemoteHttpAreRefused(): void
    {
        $this->client(['key' => 'fita_br_api_abc12345']);
        $this->client(['host' => 'http://collector.example']);
        self::assertStringContainsString('public api key', $this->warnings[0]);
        self::assertStringContainsString('HTTPS', $this->warnings[1]);
    }

    public function testEnvironmentWinsOverCode(): void
    {
        putenv('FITA_SERVICE=from-environment');
        putenv('FITA_RELEASE=r9');
        putenv('FITA_ENV=staging');
        $c = $this->client(['service' => 'from-code', 'env' => 'production', 'release' => 'r1']);
        $c->info('hello');
        $c->flush();
        $log = $this->http->items('/v1/logs')[0];
        self::assertSame(['from-environment', 'staging', 'r9'], [$log['service'], $log['env'], $log['release']]);
    }

    public function testLogsGoAsOneJsonListWithKeyInHeaderAndRedacted(): void
    {
        $c = $this->client();
        $c->info('charging order', ['order' => 88231, 'password' => 'must-not-leak', 'cpf' => '529.982.247-25', 'note' => 'cpf 529.982.247-25']);
        $c->debug('in debug'); // in production, the minimum level is info
        $c->warn('careful');
        self::assertSame([], $this->http->to('/v1/logs'), 'nothing is sent before the batch is ready');
        self::assertTrue($c->flush());
        $requests = $this->http->to('/v1/logs');
        self::assertCount(1, $requests);
        self::assertSame('Bearer ' . self::KEY, $requests[0]['headers']['authorization']);
        self::assertSame('fita-sh-php/' . Client::VERSION, $requests[0]['headers']['user-agent']);
        self::assertStringNotContainsString(self::KEY, $requests[0]['url']);
        $items = $this->http->items('/v1/logs');
        self::assertSame(['charging order', 'careful'], array_column($items, 'message'));
        self::assertSame('[redacted]', $items[0]['password']);
        self::assertSame('[redacted]', $items[0]['cpf']);
        self::assertSame('cpf [redacted]', $items[0]['note']);
        self::assertSame(88231, $items[0]['order']);
        self::assertMatchesRegularExpression('/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$/', $items[0]['dt']);
        self::assertSame('info', $items[0]['level']);
        self::assertStringNotContainsString('must-not-leak', (string) $requests[0]['body']);
    }

    public function testRedactionRunsAfterBeforeSendAndCredentialNeverLeaves(): void
    {
        $c = $this->client([
            'before_send' => static function (array $item): ?array {
                if (($item['data']['message'] ?? '') === 'outside') {
                    return null;
                }
                $item['data']['token'] = 'set-by-before-send';

                return $item;
            },
            'redact' => ['allow' => ['password', 'cpf']],
        ]);
        $c->info('inside', ['password' => 'x', 'cpf' => '1']);
        $c->info('outside');
        $c->flush();
        $items = $this->http->items('/v1/logs');
        self::assertCount(1, $items);
        self::assertSame('[redacted]', $items[0]['token']);
        self::assertSame('[redacted]', $items[0]['password']);
        self::assertSame('1', $items[0]['cpf']);
        self::assertStringContainsString('does not let through password', implode("\n", $this->warnings));
    }

    public function testErrorGoesAsSentryEnvelopeWithChainAndNoArguments(): void
    {
        $c = $this->client();
        $cause = new \RuntimeException('database timeout');
        $error = (static fn (string $password) => new \LogicException('gateway down', 0, $cause))('secret-in-the-argument');
        $id = $c->captureError($error, ['order' => 88231]);
        self::assertMatchesRegularExpression('/^[0-9a-f]{32}$/', (string) $id);
        $c->flush();
        $req = $this->http->to('/api/1/envelope/')[0];
        self::assertArrayNotHasKey('authorization', $req['headers']);
        self::assertSame('Sentry sentry_version=7, sentry_key=' . self::KEY . ', sentry_client=fita-sh-php/' . Client::VERSION, $req['headers']['x-sentry-auth']);
        [$header, $item, $body] = explode("\n", (string) $req['body']);
        self::assertSame($id, json_decode($header, true)['event_id']);
        self::assertSame(strlen($body), json_decode($item, true)['length']);
        $event = json_decode($body, true);
        self::assertSame('php', $event['platform']);
        self::assertSame(['database timeout', 'gateway down'], array_column($event['exception']['values'], 'value'));
        self::assertSame(['type' => 'generic', 'handled' => true], $event['exception']['values'][1]['mechanism']);
        self::assertSame(88231, $event['extra']['order']);
        $frame = end($event['exception']['values'][1]['stacktrace']['frames']);
        self::assertSame(__FILE__, $frame['filename']);
        self::assertStringNotContainsString('secret-in-the-argument', (string) $req['body']);
    }

    public function testEventsIdentifyAndTrack(): void
    {
        $c = $this->client();
        $c->withUser('u_4932', static function () use ($c): void {
            $c->identify('u_4932', ['email' => 'ana@example.com', 'company' => 'Shop X']);
            $c->track('purchased', ['revenue' => 129.9, 'order' => 88231]);
        });
        $c->track('without-user');
        $c->flush();
        $events = $this->http->items('/v1/events');
        self::assertSame('identify', $events[0]['type']);
        self::assertSame(['email' => 'ana@example.com', 'company' => 'Shop X'], $events[0]['traits']);
        self::assertSame(['u_4932', 'u_4932', 'server'], [$events[0]['person_id'], $events[0]['visitor_id'], $events[0]['session_id']]);
        self::assertSame(['type' => 'event', 'name' => 'purchased'], ['type' => $events[1]['type'], 'name' => $events[1]['name']]);
        self::assertSame(129.9, $events[1]['properties']['revenue']);
        self::assertSame(['server', 'server'], [$events[2]['visitor_id'], $events[2]['session_id']]);
        self::assertArrayNotHasKey('person_id', $events[2]);
    }

    public function testFlagsFallbackBeforeRulesThenLocalDecisionAndExposureOnce(): void
    {
        $c = $this->client();
        self::assertFalse($c->flag('new-checkout', false), 'before the rules, the fallback');
        self::assertSame([], $this->http->to('/v1/flags/rules'), 'flag never fetches the rules');
        self::assertTrue($c->ready(5));
        $c->withUser('u_4932', function () use ($c): void {
            self::assertTrue($c->flag('new-checkout', false));
            self::assertTrue($c->flag('new-checkout', false));
            self::assertSame('fallback', $c->variant('does-not-exist', 'fallback'));
            $c->info('with the variant');
        });
        $c->flush();
        $exposures = array_values(array_filter($this->http->items('/v1/events'), static fn (array $e): bool => $e['type'] === 'exposure'));
        self::assertCount(1, $exposures);
        self::assertSame(['new-checkout', 'on', 'u_4932'], [$exposures[0]['flag'], $exposures[0]['variant'], $exposures[0]['person_id']]);
        $log = $this->http->items('/v1/logs')[0];
        self::assertSame(['u_4932', 'on'], [$log['user_id'], $log['flag.new-checkout']]);
        $rules = $this->http->to('/v1/flags/rules')[0];
        self::assertStringEndsWith('/v1/flags/rules?env=production', $rules['url']);
        self::assertSame('Bearer ' . self::KEY, $rules['headers']['authorization']);
    }

    public function testRulesAndExposuresSurviveToTheNextRequest(): void
    {
        $first = $this->client([], 'web');
        self::assertTrue($first->ready(5));
        $first->withUser('u1', static fn () => $first->flag('new-checkout', false));
        $first->flush();
        $first->close();
        $count = count($this->http->requests);

        // the next request: another process, the same directory
        $next = $this->client([], 'web', new FakeHttp());
        self::assertTrue($next->ready(0.0), 'the rules come from what is kept between requests');
        self::assertTrue($next->withUser('u1', static fn () => $next->flag('new-checkout', false)));
        $next->flush();
        self::assertSame([], $this->http->requests, 'neither the rules again, nor a repeated exposure');
        self::assertGreaterThan(0, $count);
    }

    public function testRulesRefreshWithEtagWhenStaleOnlyAtTheEndOrTick(): void
    {
        $c = $this->client([], 'cli');
        $c->ready(5);
        $this->clock += 40;
        self::assertTrue($c->flag('new-checkout', true));
        self::assertCount(1, $this->http->to('/v1/flags/rules'));
        $this->http->plan['/v1/flags/rules'] = [['status' => 304]];
        $c->info('a log triggers the tick');
        $rules = $this->http->to('/v1/flags/rules');
        self::assertCount(2, $rules);
        self::assertSame('"r1"', $rules[1]['headers']['if-none-match']);
    }

    public function testRefusalIsDroppedWithWarningAndNotRetried(): void
    {
        $c = $this->client();
        $this->http->plan['/v1/logs'] = [['status' => 401, 'body' => '{"error":{"code":"invalid_key"}}']];
        $c->info('a');
        self::assertTrue($c->flush());
        self::assertTrue($c->flush());
        self::assertCount(1, $this->http->to('/v1/logs'));
        self::assertStringContainsString('the key was rejected', implode("\n", $this->warnings));
    }

    public function testRedirectIsARefusal(): void
    {
        $c = $this->client();
        $this->http->plan['/v1/logs'] = [['status' => 302, 'headers' => ['location' => 'https://other.example/']]];
        $c->info('a');
        $c->flush();
        $c->flush();
        self::assertCount(1, $this->http->to('/v1/logs'));
        self::assertStringContainsString('does not follow redirects', implode("\n", $this->warnings));
    }

    public function testRetryWithBackoffAndRetryAfter(): void
    {
        $c = $this->client();
        $this->http->plan['/v1/logs'] = [['status' => 503], ['status' => 429, 'headers' => ['retry-after' => '1.5']], ['status' => 202]];
        $c->info('a');
        self::assertTrue($c->flush(10));
        self::assertCount(3, $this->http->to('/v1/logs'));
        self::assertEqualsWithDelta([1.0, 1.5], $this->slept, 0.001);
    }

    public function testInParallelEachQueueKeepsItsOwnRetryAndRefusal(): void
    {
        $http = new FakeHttp();
        $http->parallel = true;
        // on the web, nothing is sent in the middle of the request: the four queues wait for the flush
        $c = $this->client([], 'web', $http);
        $this->http->plan['/v1/logs'] = [['status' => 503], ['status' => 202]];
        $this->http->plan['/api/1/envelope/'] = [['status' => 429, 'headers' => ['retry-after' => '1.5']], ['status' => 202]];
        $this->http->plan['/v1/events'] = [['status' => 302, 'headers' => ['location' => 'https://other.example/']]];
        $this->http->plan['/v1/traces'] = [['status' => 401, 'body' => '{"error":{"code":"invalid_key"}}']];
        $c->info('a');
        $c->captureError(new \RuntimeException('b'));
        $c->identify('u_1', ['company' => 'Shop X']);
        $c->pushSpans(['resource' => ['attributes' => []], 'scopeSpans' => []]);
        // the four queues go out in parallel, and nobody waits for the next attempt holding a process of the site
        self::assertFalse($c->flush(10));
        self::assertSame([], $this->slept);
        self::assertEqualsCanonicalizing(['/v1/logs', '/api/1/envelope/', '/v1/events', '/v1/traces'], $this->http->rounds[0]);
        // afterwards, each one with its own wait (1 s for the logs, 1.5 s from Retry-After)
        foreach ([0.9, 0.2, 0.5] as $later) {
            $this->clock += $later;
            $c->flush();
        }
        self::assertSame([['/v1/logs'], ['/api/1/envelope/']], array_slice($this->http->rounds, 1));
        // the rejection and the redirect are not repeated
        self::assertCount(1, $this->http->to('/v1/events'));
        self::assertCount(1, $this->http->to('/v1/traces'));
        $warnings = implode("\n", $this->warnings);
        self::assertStringContainsString('does not follow redirects', $warnings);
        self::assertStringContainsString('the key was rejected', $warnings);
        self::assertTrue($c->flush());
        self::assertCount(2, $this->http->to('/v1/logs'));
    }

    public function testInParallelWhatWaitedOnDiskGoesWithTheQueues(): void
    {
        $down = new FakeHttp();
        $down->plan['/v1/logs'] = array_fill(0, 10, ['status' => 0]);
        $c = $this->client([], 'web', $down);
        $c->info('stored');
        self::assertFalse($c->close(2.0));
        self::assertNotEmpty(glob($this->cacheDir . '/queue-*.items'));

        $this->clock += 5;
        $up = new FakeHttp();
        $up->parallel = true;
        $next = $this->client([], 'web', $up);
        $next->info('new');
        self::assertTrue($next->flush());
        // the earlier one and the current one go out in the same request, in order
        self::assertSame([['/v1/logs']], $up->rounds);
        self::assertSame(['stored', 'new'], array_column($up->items('/v1/logs'), 'message'));
        self::assertSame([], glob($this->cacheDir . '/queue-*.items*'));
    }

    public function testInCliTheBatchLeavesOnTheFirstCallAfterOneSecond(): void
    {
        $c = $this->client([], 'cli');
        $c->info('first');
        self::assertSame([], $this->http->to('/v1/logs'));
        $this->clock += 1.1;
        $c->info('second');
        self::assertCount(2, $this->http->items('/v1/logs'));
    }

    public function testInWebNothingLeavesDuringTheRequest(): void
    {
        $c = $this->client([], 'web');
        for ($i = 0; $i < 600; $i++) {
            $c->info('line ' . $i);
        }
        $this->clock += 5;
        $c->info('one more');
        self::assertSame([], $this->http->requests);
        $c->flush();
        self::assertCount(601, $this->http->items('/v1/logs'));
        self::assertCount(2, $this->http->to('/v1/logs'), 'at most 500 per batch');
    }

    public function testFullQueueDropsDebugFirstAndErrorsLast(): void
    {
        $c = $this->client(['buffer_bytes' => 4000, 'log_level' => 'debug'], 'web');
        for ($i = 0; $i < 20; $i++) {
            $c->debug(str_repeat('d', 100));
        }
        for ($i = 0; $i < 10; $i++) {
            $c->error(str_repeat('e', 100));
        }
        $c->flush();
        $levels = array_count_values(array_column($this->http->items('/v1/logs'), 'level'));
        self::assertSame(10, $levels['error']);
        self::assertLessThan(20, $levels['debug'] ?? 0);
        self::assertStringContainsString('is full', implode("\n", $this->warnings));
    }

    public function testWhatDidNotLeaveIsKeptOnDiskForTheNextRequest(): void
    {
        $down = new FakeHttp();
        $down->plan['/v1/logs'] = array_fill(0, 10, ['status' => 0]);
        $c = $this->client([], 'web', $down);
        $c->info('stored');
        self::assertFalse($c->close(2.0));
        self::assertNotEmpty(glob($this->cacheDir . '/queue-*.items'));
        $file = glob($this->cacheDir . '/queue-*.items')[0];
        self::assertSame(0600, fileperms($file) & 0777);
        self::assertSame(0700, fileperms($this->cacheDir) & 0777);

        // the next request, with Fita back, sends what was left (after the backoff)
        $this->clock += 5;
        $up = new FakeHttp();
        $next = $this->client([], 'web', $up);
        $next->info('new');
        self::assertTrue($next->flush());
        self::assertSame(['stored', 'new'], array_column($up->items('/v1/logs'), 'message'));
        self::assertSame([], glob($this->cacheDir . '/queue-*.items*'));
    }

    public function testCacheDirOfSomeoneElseOrOpenIsRefused(): void
    {
        mkdir($this->cacheDir, 0777);
        chmod($this->cacheDir, 0777);
        $c = $this->client();
        self::assertStringContainsString('0700', implode("\n", $this->warnings));
        // it keeps working, only without keeping anything between requests
        $c->info('still sent');
        $c->flush();
        self::assertCount(1, $this->http->items('/v1/logs'));
        self::assertSame([], glob($this->cacheDir . '/*'));
    }

    public function testPublicCallsNeverThrow(): void
    {
        $c = $this->client(['before_send' => static function (): never {
            throw new \RuntimeException('fault in the app');
        }]);
        $loop = new \stdClass();
        $loop->self = $loop;
        $c->info('cycle', ['o' => $loop, 'f' => static fn () => 1, 'r' => fopen('php://memory', 'r'), 'nan' => NAN]);
        $c->captureError('just a text');
        $c->captureError(['one' => 'array']);
        $c->identify('');
        $c->track('');
        self::assertFalse($c->variant('x', 'y') === 'z');
        $this->http->onRequest = static function (): never {
            throw new \Error('network broken in a strange way');
        };
        self::assertFalse($c->flush());
        self::assertTrue($c->close(0.1) || true);
        self::assertStringContainsString('before_send', implode("\n", $this->warnings));
        Fita::doesNotExist();
        self::assertTrue(true);
    }

    public function testDevelopmentPrintsInsteadOfSending(): void
    {
        $c = $this->client(['env' => 'development']);
        $c->info('only on screen', ['password' => 'x']);
        $c->flush();
        self::assertSame([], $this->http->requests);
        self::assertStringContainsString('(development, not sent) log', implode("\n", $this->warnings));
        self::assertStringNotContainsString('"password":"x"', implode("\n", $this->warnings));
    }

    public function testPsr3LoggerGoesToFita(): void
    {
        $c = $this->client();
        $log = new Psr3Logger('payments', $c);
        $log->critical('order {order} failed', ['order' => 7, 'exception' => new \RuntimeException('x')]);
        $log->notice('notice');
        $c->flush();
        $items = $this->http->items('/v1/logs');
        self::assertSame(['error', 'order 7 failed', 'payments'], [$items[0]['level'], $items[0]['message'], $items[0]['logger']]);
        self::assertSame('RuntimeException', $items[0]['error']['name']);
        self::assertSame('info', $items[1]['level']);
    }

    public function testPhpWarningsBecomeLogsAndPhpStillHandlesThem(): void
    {
        $c = $this->client(['php_errors' => true]);
        $level = error_reporting(E_ALL);
        $seen = [];
        set_error_handler(static function (int $no, string $str) use (&$seen): bool {
            $seen[] = $str;

            return true;
        });
        try {
            $c2 = $this->client(['php_errors' => true]);
            trigger_error('order 88231 confirmed', E_USER_NOTICE);
            @trigger_error('silenced by @', E_USER_WARNING);
            $c2->flush();
            $c2->close();
        } finally {
            restore_error_handler();
            error_reporting($level);
        }
        $items = $this->http->items('/v1/logs');
        self::assertSame(['order 88231 confirmed'], array_column($items, 'message'));
        self::assertSame(['info', 'php', 'E_USER_NOTICE'], [$items[0]['level'], $items[0]['logger'], $items[0]['php_error']]);
        self::assertSame(['order 88231 confirmed', 'silenced by @'], $seen, 'the earlier handler keeps receiving');
        $c->close();
    }

    public function testTheSameErrorIsSentOnce(): void
    {
        $c = $this->client();
        $error = new \RuntimeException('once');
        $id = $c->captureError($error);
        self::assertSame($id, $c->captureUnhandled($error, 'laravel'));
        $c->captureError(new \RuntimeException('another'));
        $c->flush();
        self::assertCount(2, $this->http->to('/api/1/envelope/'));
    }

    public function testRequestUserHoldsUntilClearedAndWithUserWins(): void
    {
        $c = $this->client();
        $c->setRequestUser(42);
        $c->info('from the request');
        $c->withUser('u9', static fn () => $c->info('from inside'));
        $c->setRequestUser(null);
        $c->info('without a user');
        $c->flush();
        $logs = $this->http->items('/v1/logs');
        self::assertSame(['42', 'u9', null], array_map(static fn ($l) => $l['user_id'] ?? null, $logs));
    }
}
