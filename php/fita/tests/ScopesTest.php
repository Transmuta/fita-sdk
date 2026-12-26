<?php

declare(strict_types=1);

namespace FitaSh\Tests;

use FitaSh\Client;
use FitaSh\Tests\Support\FakeClient;
use FitaSh\Tests\Support\FakeHttp;
use PHPUnit\Framework\TestCase;

/**
 * Who and what goes with a log, an error and an event: `withUser`, `withFields`, the last steps, the route and the
 * device, and none of it crossing from one request to the next.
 */
final class ScopesTest extends TestCase
{
    use FakeClient;

    /** @return list<array<string, mixed>> */
    private function errors(): array
    {
        return array_map(
            static fn (array $r): array => json_decode(explode("\n", (string) $r['body'])[2], true),
            $this->http->to('/api/1/envelope/'),
        );
    }

    /** @return list<array<string, mixed>> */
    private function logs(): array
    {
        return $this->http->items('/v1/logs');
    }

    /** @param list<array<string, mixed>> $crumbs */
    private static function steps(array $crumbs): array
    {
        return array_map(static fn (array $c): string => $c['message'] ?? $c['data']['method'] . ' ' . $c['data']['url'], $crumbs);
    }

    public function testFieldsGoInEveryLogAndErrorInsideAndTheInnerOnesWin(): void
    {
        $c = $this->client();
        $got = $c->withFields(['tenant' => 'acme', 'step' => 'cart'], static function () use ($c): int {
            $c->info('one', ['n' => 1]);
            $c->withFields(['step' => 'pay'], static function () use ($c): void {
                $c->info('two');
                $c->captureError(new \RuntimeException('broke'), ['tenant' => 'mine']);
            });

            return 7;
        });
        $c->info('outside');
        $c->flush();
        self::assertSame(7, $got);
        [$one, $two, $outside] = $this->logs();
        self::assertSame(['acme', 'cart', 1], [$one['tenant'], $one['step'], $one['n']]);
        self::assertSame(['acme', 'pay'], [$two['tenant'], $two['step']]);
        self::assertArrayNotHasKey('tenant', $outside);
        self::assertSame(['tenant' => 'mine', 'step' => 'pay'], $this->errors()[0]['extra']);
    }

    public function testASecretInWithFieldsIsHidden(): void
    {
        $c = $this->client();
        $c->withFields(['password' => 'hunter2'], static fn () => $c->info('in'));
        $c->flush();
        self::assertStringNotContainsString('hunter2', (string) $this->http->to('/v1/logs')[0]['body']);
    }

    public function testAnErrorCarriesTheStepsOfItsRequestAndOnlyThose(): void
    {
        $c = $this->client();
        $c->info('before any request');
        $c->beginRequest('GET');
        $c->info('of another request');
        $c->beginRequest('GET');
        $c->warn('cart opened', ['secret' => 'x']);
        $done = $c->outgoing('post', 'https://user:pass@api.shop.example/pay?card=1');
        self::assertNotNull($done);
        $done(201);
        $c->captureError(new \RuntimeException('broke'));
        $c->endWork();
        $c->captureError(new \RuntimeException('outside'));
        $c->flush();
        [$inside, $outside] = $this->errors();
        $crumbs = $inside['breadcrumbs']['values'];
        self::assertSame(['cart opened', 'POST https://api.shop.example/pay'], self::steps($crumbs));
        self::assertSame(['warning', 201], [$crumbs[0]['level'], $crumbs[1]['data']['status_code']]);
        self::assertArrayNotHasKey('breadcrumbs', $outside);
    }

    public function testBreadcrumbsOffAndWithTheWholePath(): void
    {
        $c = $this->client(['breadcrumbs' => false]);
        $c->withUser('u1', static function () use ($c): void {
            $c->info('a step');
            self::assertNull($c->outgoing('GET', 'https://a.example/'));
            $c->captureError(new \RuntimeException('broke'));
        });
        $c->flush();
        self::assertArrayNotHasKey('breadcrumbs', $this->errors()[0]);

        $url = 'https://hooks.slack.com/services/T0/B0/abc';
        foreach ([[true, 'https://hooks.slack.com/[redacted]'], [['full_paths' => true], $url]] as [$option, $expected]) {
            $this->http = new FakeHttp();
            $c = $this->client(['breadcrumbs' => $option, 'cache_dir' => false]);
            $c->withUser('u1', static function () use ($c, $url): void {
                ($c->outgoing('GET', $url) ?? self::fail('no step'))(200);
                $c->captureError(new \RuntimeException('broke'));
            });
            $c->flush();
            self::assertSame(['GET ' . $expected], self::steps($this->errors()[0]['breadcrumbs']['values']));
        }
    }

    public function testALogBelowTheLevelIsNotAStep(): void
    {
        $c = $this->client();
        $c->withUser('u1', static function () use ($c): void {
            $c->debug('left out in production');
            $c->captureError(new \RuntimeException('broke'));
        });
        $c->flush();
        self::assertArrayNotHasKey('breadcrumbs', $this->errors()[0]);
    }

    public function testNothingOfARequestReachesTheNextInAWorker(): void
    {
        $c = $this->client();
        $c->ready();
        $c->beginRequest('GET', null, '/a', 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) Mobile/15E148');
        $c->setRequestUser('ana');
        $c->identify('ana', ['email' => 'ana@example.com']);
        $c->requestRoute('/orders/{id}');
        $c->flag('new-checkout', false);
        $c->track('first');
        $c->beginRequest('GET', null, '/b');
        $c->info('second');
        $c->track('second');
        $c->captureError(new \RuntimeException('second'));
        $c->flush();
        $events = array_column(array_filter($this->http->items('/v1/events'), static fn (array $e): bool => $e['type'] === 'event'), null, 'name');
        self::assertSame(['/orders/{id}', 'ana'], [$events['first']['path'], $events['first']['person_id']]);
        self::assertArrayNotHasKey('path', $events['second']);
        self::assertSame('server', $events['second']['visitor_id']);
        self::assertArrayNotHasKey('user_id', $this->logs()[0]);
        self::assertArrayNotHasKey('flag.new-checkout', $this->logs()[0]);
        self::assertArrayNotHasKey('user', $this->errors()[0]);
        self::assertSame(['second'], self::steps($this->errors()[0]['breadcrumbs']['values']));
    }

    public function testAJobInsideARequestStartsFromZeroAndTheRequestWaitsForIt(): void
    {
        $c = $this->client();
        $c->beginRequest('GET');
        $c->setRequestUser('ana');
        $c->withFields(['tenant' => 'acme'], static function () use ($c): void {
            $c->beginWork(1);
            $c->info('in the job');
            $c->beginWork(2);
            $c->setRequestUser('bia');
            $c->endWork(2);
            $c->info('still in the job');
            $c->endWork(1);
            $c->endWork(9);
            $c->info('back');
        });
        $c->flush();
        [$job, $still, $back] = $this->logs();
        self::assertArrayNotHasKey('user_id', $job);
        self::assertArrayNotHasKey('tenant', $job);
        self::assertArrayNotHasKey('user_id', $still);
        self::assertSame(['ana', 'acme'], [$back['user_id'], $back['tenant']]);
    }

    public function testAnErrorThatLeavesWithUserKeepsWhoAndWhatWasAroundIt(): void
    {
        $c = $this->client();
        $error = new \RuntimeException('escaped');
        try {
            $c->withUser('ana', static fn () => $c->withFields(['order' => 7], static function () use ($c, $error): never {
                $c->info('last step');
                throw $error;
            }), ['email' => 'ana@example.com']);
            self::fail('the error belongs to the app');
        } catch (\RuntimeException $caught) {
            self::assertSame($error, $caught);
        }
        $c->info('outside');
        $c->captureError($error);
        $c->flush();
        [$event] = $this->errors();
        self::assertSame(['id' => 'ana', 'email' => 'ana@example.com'], $event['user']);
        self::assertSame(['order' => 7], $event['extra']);
        self::assertSame(['last step'], self::steps($event['breadcrumbs']['values']));
        self::assertArrayNotHasKey('user_id', $this->logs()[1]);
    }

    public function testNobodySignedInIsNobody(): void
    {
        $c = $this->client();
        $c->ready();
        foreach ([null, '', ' ', 'undefined', 'null'] as $nobody) {
            self::assertSame('ran', $c->withUser($nobody, static function () use ($c): string {
                $c->info('nobody');
                $c->flag('new-checkout', false);

                return 'ran';
            }));
            $c->setRequestUser($nobody);
            $c->identify($nobody, ['email' => 'x@example.com']);
        }
        $c->flush();
        foreach ($this->logs() as $log) {
            self::assertArrayNotHasKey('user_id', $log);
        }
        self::assertSame([], $this->http->to('/v1/events'));
        self::assertTrue($this->warned("identify needs the user's id"));
    }

    public function testTheTraitsOfWithUserDecideTheFlagAndAreNotSent(): void
    {
        $this->http = new FakeHttp();
        $who = ['kind' => 'property', 'prop' => 'plan', 'op' => '=', 'value' => 'pro'];
        $this->http->plan['/v1/flags/rules'] = [['status' => 200, 'body' => (string) json_encode(['flags' => [
            ['rules' => [['who' => $who, 'percent' => 100, 'split' => ['on' => 100]]]] + FakeHttp::flag('beta'),
        ]])]];
        $c = $this->client();
        $c->ready();
        $ask = static fn (): bool => $c->flag('beta', false);
        self::assertTrue($c->withUser('u1', $ask, ['properties' => ['plan' => 'pro']]));
        self::assertFalse($c->withUser('u2', $ask, ['properties' => ['plan' => 'free']]));
        self::assertTrue($c->withUser('u3', static function () use ($c, $ask): bool {
            $c->identify('u3', ['properties' => ['plan' => 'pro']]);

            return $ask();
        }, ['email' => 'a@example.com']));
        $c->flush();
        $sent = (string) json_encode($this->http->items('/v1/events'));
        self::assertStringNotContainsString('plan', $sent);
    }

    public function testTheDeviceComesFromTheRequestAndTheAppsOwnWins(): void
    {
        $body = (string) json_encode(['flags' => [['rules' => [['who' => ['kind' => 'device', 'value' => 'mobile'], 'percent' => 100, 'split' => ['on' => 100]]]] + FakeHttp::flag('app')]]);
        $phone = 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148 Safari/604.1';
        $_SERVER['HTTP_USER_AGENT'] = $phone;
        try {
            $this->http = new FakeHttp();
            $this->http->plan['/v1/flags/rules'] = [['status' => 200, 'body' => $body]];
            $c = $this->client([], 'web');
            $c->ready();
            self::assertTrue($c->flag('app', false), 'on the web, from the start');
        } finally {
            unset($_SERVER['HTTP_USER_AGENT']);
        }
        $c->beginRequest('GET', null, '/', 'curl/8');
        self::assertFalse($c->flag('app', false));
        $c->beginRequest('GET', null, '/', $phone);
        self::assertTrue($c->withUser('u1', static fn (): bool => $c->flag('app', false)));
        self::assertFalse($c->withUser('u1', static fn (): bool => $c->flag('app', false), ['device' => 'desktop']));
    }

    public function testKeepPropertiesSendsOnlyTheNamedOnes(): void
    {
        $c = $this->client(['keep_properties' => ['plan', ' ']]);
        $c->identify('u1', ['email' => 'a@example.com', 'name' => 'Ana', 'properties' => ['plan' => 'pro', 'cpf' => '123']]);
        $c->flush();
        self::assertSame(['email' => 'a@example.com', 'properties' => ['plan' => 'pro']], $this->http->items('/v1/events')[0]['traits']);
        $this->client(['keep_properties' => ['plan', 7], 'cache_dir' => false]);
        self::assertTrue($this->warned('keep_properties must be a list of property names'));
    }

    public function testFibersThatTakeTurnsDoNotSeeEachOther(): void
    {
        $c = $this->client();
        $work = static fn (string $who): \Fiber => new \Fiber(static function () use ($c, $who): void {
            $c->withUser($who, static fn () => $c->withFields(['of' => $who], static function () use ($c, $who): void {
                $c->info($who . ' starts');
                \Fiber::suspend();
                $c->info($who . ' ends');
            }));
        });
        $c->withFields(['main' => true], static function () use ($work, $c): void {
            [$ana, $bia] = [$work('ana'), $work('bia')];
            $ana->start();
            $bia->start();
            $c->info('main');
            $ana->resume();
            $bia->resume();
        });
        $c->flush();
        foreach ($this->logs() as $log) {
            self::assertTrue($log['main']);
            $who = explode(' ', $log['message'])[0];
            self::assertSame($who === 'main' ? null : $who, $log['user_id'] ?? null);
            self::assertSame($who === 'main' ? null : $who, $log['of'] ?? null);
        }
        self::assertCount(5, $this->logs());
    }

    public function testAnErrorInPlaceOfTheFieldsAndNothingCaptured(): void
    {
        $c = $this->client();
        $c->error('payment failed', new \LogicException('refused', 0, new \RuntimeException('the cause')));
        self::assertIsString($c->captureError(null));
        $c->flush();
        $error = $this->logs()[0]['error'];
        self::assertStringContainsString('refused', (string) json_encode($error));
        self::assertStringContainsString('the cause', (string) json_encode($error));
        self::assertStringStartsWith('No error was given', $this->errors()[0]['exception']['values'][0]['value']);
    }

    public function testACallBeforeInitWarnsOnceAndOneAfterCloseDoesNot(): void
    {
        $lines = [];
        $new = static function () use (&$lines): Client {
            return new Client(['http' => new FakeHttp(), 'mode' => 'cli', 'writer' => static function (string $line) use (&$lines): void {
                $lines[] = $line;
            }]);
        };
        $c = $new();
        self::assertSame('x', $c->variant('a', 'x'));
        $c->info('lost');
        self::assertCount(1, $lines);
        self::assertStringContainsString('Fita::variant was used before Fita::init', $lines[0]);
        $lines = [];
        putenv('FITA_ENABLED=false');
        $new()->info('off');
        putenv('FITA_ENABLED');
        $closed = $new();
        $closed->close();
        $closed->info('late');
        self::assertSame([], $lines);
    }
}
