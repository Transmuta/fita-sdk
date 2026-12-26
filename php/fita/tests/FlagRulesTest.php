<?php

declare(strict_types=1);

namespace FitaSh\Tests;

use FitaSh\Client;
use FitaSh\Internal\FlagRules;
use FitaSh\Internal\Flags;
use FitaSh\Internal\Store;
use FitaSh\Tests\Support\Contract;
use FitaSh\Tests\Support\FakeClient;
use FitaSh\Tests\Support\FakeHttp;
use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;

/**
 * The flag rules with Fita failing, and the "cohort" rule, which only Fita can answer.
 */
final class FlagRulesTest extends TestCase
{
    use Contract;
    use FakeClient;

    /** @param array<string, mixed> $flag */
    private function rules(array $flag): void
    {
        $this->http = new FakeHttp();
        $this->http->plan['/v1/flags/rules'] = [['status' => 200, 'body' => (string) json_encode(['flags' => [$flag + FakeHttp::flag('vip')]])]];
    }

    private function cohortFlag(): void
    {
        $this->rules(['rules' => [['who' => ['kind' => 'cohort', 'value' => 'vips'], 'percent' => 100, 'split' => ['on' => 100]]]]);
    }

    private static function answer(string $variant): array
    {
        return ['status' => 200, 'body' => (string) json_encode(['flags' => ['vip' => ['variant' => $variant, 'value' => 'x']]])];
    }

    /** @param array<string, mixed> $traits */
    private function flagOf(Client $c, string $person, array $traits = []): bool
    {
        return $c->withUser($person, static fn (): bool => $c->flag('vip', false), $traits);
    }

    public function testTheAnswersFitaGivesAreAcceptedOrRefusedAsTheContractSays(): void
    {
        foreach (self::load('flag_rules.json')['cases'] as $case) {
            // as text: an empty list and an empty object are not the same body
            $rules = FlagRules::fromAnswer((string) json_encode($case['body']));
            self::assertSame($case['expected']['keys'], $rules === null ? null : array_keys($rules), $case['name']);
        }
    }

    public function testRulesInAnUnknownShapeKeepTheLastOnesAndWarnOnce(): void
    {
        $this->http = new FakeHttp();
        $c = $this->client();
        self::assertTrue($c->ready());
        $this->http->plan['/v1/flags/rules'] = array_fill(0, 3, ['status' => 200, 'headers' => ['etag' => '"new"'], 'body' => '{"schema":2,"flags":[]}']);
        for ($i = 0; $i < 3; $i++) {
            $this->clock += 40;
            $c->endOfWork();
            $c->info('a call, on which the rules are refreshed');
        }
        self::assertTrue($c->flag('new-checkout', false), 'the last rules it understood');
        self::assertCount(1, array_filter($this->warnings, static fn (string $w): bool => str_contains($w, 'update fita-sh/fita')));
        $asked = $this->http->to('/v1/flags/rules');
        self::assertCount(4, $asked, 'at the normal interval');
        self::assertSame('"r1"', $asked[3]['headers']['if-none-match'], 'never the ETag of the refused answer');
    }

    public function testTheCohortIsAskedForTheWholePerson(): void
    {
        $this->cohortFlag();
        $this->http->plan['/v1/flags'] = [self::answer('off'), self::answer('on')];
        $c = $this->client();
        $c->ready();
        $this->flagOf($c, 'u1', ['properties' => ['plan' => 'free']]);
        $this->flagOf($c, 'u1', ['properties' => ['plan' => 'pro']]);
        $c->flush();
        self::assertFalse($this->flagOf($c, 'u1', ['properties' => ['plan' => 'free']]));
        self::assertTrue($this->flagOf($c, 'u1', ['properties' => ['plan' => 'pro']]));
    }

    public function testACohortRuleCountsTheExposureOnlyAfterFitaAnswers(): void
    {
        $this->cohortFlag();
        $this->http->plan['/v1/flags'] = [self::answer('on')];
        $c = $this->client();
        $c->ready();
        self::assertFalse($this->flagOf($c, 'u1'));
        $c->flush();
        self::assertSame([], $this->http->to('/v1/events'), 'the answer was about to change');
        self::assertTrue($this->flagOf($c, 'u1'));
        $c->flush();
        self::assertSame(['on'], array_column($this->http->items('/v1/events'), 'variant'));
    }

    public function testTheSamePersonInAnotherVariantCountsAgain(): void
    {
        $this->rules([]);
        $c = $this->client();
        $c->ready();
        $this->flagOf($c, 'u1');
        $this->flagOf($c, 'u1');
        $this->http->plan['/v1/flags/rules'] = [['status' => 200, 'body' => (string) json_encode(['flags' => [FakeHttp::flag('vip', false)]])]];
        $this->clock += 40;
        $c->flush();
        $c->info('refreshes the rules');
        $this->flagOf($c, 'u1');
        $c->flush();
        self::assertSame(['on', 'off'], array_column($this->http->items('/v1/events'), 'variant'));
    }

    public function testAllFlagsAndTheOnesForTheBrowserWithoutExposure(): void
    {
        $this->http = new FakeHttp();
        $body = ['flags' => [['client_side' => true] + FakeHttp::flag('open'), ['client_side' => false] + FakeHttp::flag('secret', false), FakeHttp::flag('unsaid')]];
        $this->http->plan['/v1/flags/rules'] = [['status' => 200, 'body' => (string) json_encode($body)]];
        $c = $this->client();
        self::assertSame([], $c->getAllFlags(), 'before the rules');
        $c->ready();
        [$all, $browser] = $c->withUser('u1', static fn (): array => [$c->getAllFlags(), $c->getBrowserFlags()]);
        self::assertSame(['open' => ['variant' => 'on', 'value' => 'true'], 'secret' => ['variant' => 'off', 'value' => 'false'], 'unsaid' => ['variant' => 'on', 'value' => 'true']], $all);
        self::assertSame(['open' => ['variant' => 'on', 'value' => 'true']], $browser);
        $c->flush();
        self::assertSame([], $this->http->to('/v1/events'));
        self::assertSame([], $this->warnings);
        self::assertSame('{}', $c->toHtmlJson([]));
        self::assertSame('{"a":"\\u003C/script\\u003E"}', $c->toHtmlJson(['a' => '</script>']));
    }

    public function testAFitaThatDoesNotSayWhichFlagsTheBrowserSeesGivesNone(): void
    {
        $c = $this->client();
        $c->ready();
        self::assertSame([], $c->getBrowserFlags());
        self::assertTrue($this->warned('getBrowserFlags() gives none'));
        self::assertNotSame([], $c->getAllFlags());
    }

    public function testReadyTriesAgainUntilTheRulesArrive(): void
    {
        $this->http = new FakeHttp();
        $this->http->plan['/v1/flags/rules'] = [['status' => 0], ['status' => 503]];
        $c = $this->client();
        self::assertTrue($c->ready(5));
        self::assertEqualsWithDelta([0.5, 1.0], $this->slept, 0.001);
        self::assertCount(3, $this->http->to('/v1/flags/rules'));
        self::assertTrue($c->flag('new-checkout', false));
    }

    public function testReadyGivesUpOnTimeAndTheNextPageDoesNotWait(): void
    {
        $this->http = new FakeHttp();
        $this->http->plan['/v1/flags/rules'] = array_fill(0, 50, ['status' => 0]);
        $started = $this->clock;
        self::assertFalse($this->client([], 'web')->ready(2));
        self::assertLessThanOrEqual(2.0, $this->clock - $started);
        $asked = count($this->http->requests);
        self::assertFalse($this->client([], 'web')->ready(2), 'another page has just seen Fita down');
        self::assertCount($asked, $this->http->requests);
    }

    public function testARefusedKeyWarnsAndIsNotAskedAgainForFiveMinutes(): void
    {
        $this->http = new FakeHttp();
        $this->http->plan['/v1/flags/rules'] = [['status' => 401]];
        $c = $this->client();
        $c->info('the tick fetches the rules');
        self::assertTrue($this->warned('flags: the key was rejected'));
        $this->clock += 299;
        $c->info('not yet');
        self::assertCount(1, $this->http->to('/v1/flags/rules'));
        $this->clock += 2;
        $c->info('now');
        self::assertCount(2, $this->http->to('/v1/flags/rules'));
        self::assertTrue($c->flag('new-checkout', false));
    }

    public function testWhileAnotherProcessFetchesTheRulesThisOneDoesNot(): void
    {
        $c = $this->client();
        $other = new Store('fita_br_sec_test1234567890|http://127.0.0.1:9|production', $this->cacheDir);
        self::assertTrue($other->lock('rules'));
        $c->info('one');
        self::assertSame([], $this->http->to('/v1/flags/rules'));
        $other->unlock('rules');
        $c->info('two');
        self::assertCount(1, $this->http->to('/v1/flags/rules'));
    }

    /** An app that is ending does not change behavior halfway. */
    public function testAfterCloseTheLastRulesDecideWithoutAskingNorExposing(): void
    {
        $this->rules(['rules' => [['who' => ['kind' => 'cohort', 'value' => 'vips'], 'percent' => 100, 'split' => ['on' => 100]]]]);
        $this->http->plan['/v1/flags'] = [self::answer('on')];
        $rules = json_decode($this->http->plan['/v1/flags/rules'][0]['body'], true);
        $rules['flags'][] = FakeHttp::flag('new');
        $this->http->plan['/v1/flags/rules'][0]['body'] = (string) json_encode($rules);
        $c = $this->client();
        $c->ready();
        $this->flagOf($c, 'u1');
        self::assertTrue($c->close());
        $sent = count($this->http->requests);
        // whoever already had the cohort answer keeps it, and whoever did not is decided without the cohort, not with
        // the fallback
        self::assertTrue($this->flagOf($c, 'u1'));
        self::assertSame('off', $c->withUser('u2', static fn (): string => $c->variant('vip', 'fallback')));
        self::assertTrue($c->withUser('u2', static fn (): bool => $c->flag('new', false)));
        self::assertTrue($c->flag('no-rule', true));
        $c->flush();
        self::assertCount($sent, $this->http->requests);
        self::assertFalse($this->warned('internal error'));
        // the exposure of whoever asked after close has still not been sent: the next process's one goes out
        $next = $this->client();
        $next->ready();
        $next->withUser('u2', static fn (): bool => $next->flag('new', false));
        $next->flush();
        self::assertContains('new', array_column($this->http->items('/v1/events'), 'flag'));
    }

    public function testAConfigFlagAnswersTheValueAndTheOthersTheVariant(): void
    {
        $this->rules(['kind' => 'config', 'variants' => [['key' => 'on', 'value' => 'blue'], ['key' => 'off', 'value' => 'gray']]]);
        $c = $this->client();
        self::assertSame('before', $c->variant('vip', 'before'));
        $c->ready();
        self::assertSame('blue', $c->variant('vip', 'before'));
        $this->rules([]);
        $c = $this->client(['cache_dir' => false]);
        $c->ready();
        self::assertSame('on', $c->variant('vip', 'before'));
    }

    public function testTheCohortIsAskedAtTheEndOfThePageAndAnswersTheNextOnes(): void
    {
        $this->cohortFlag();
        $this->http->plan['/v1/flags'] = [self::answer('on')];
        $page = $this->client([], 'web');
        $page->ready();
        $page->setRequestUser('u1');
        $page->identify('u1', ['email' => 'ana@example.com', 'name' => 'Ana']);
        self::assertFalse($page->flag('vip', false), 'until the answer arrives, the cohort rule does not match');
        self::assertSame([], $this->http->to('/v1/flags'), 'never in the middle of flag');
        $page->flush();
        $asked = $this->http->to('/v1/flags');
        self::assertCount(1, $asked);
        self::assertSame('Bearer fita_br_sec_test1234567890', $asked[0]['headers']['authorization']);
        self::assertSame(['env' => 'production', 'context' => ['id' => 'u1', 'email' => 'ana@example.com']], json_decode((string) $asked[0]['body'], true));

        // the next page, in another process: the answer came from disk, and is good for 60 s
        $ana = ['email' => 'ana@example.com', 'name' => 'Ana'];
        $next = $this->client([], 'web');
        self::assertTrue($this->flagOf($next, 'u1', $ana));
        $next->flush();
        self::assertCount(1, $this->http->to('/v1/flags'));

        // once expired, it still answers, and is asked about again
        $this->clock += 61;
        $this->http->plan['/v1/flags'] = [self::answer('off')];
        $late = $this->client([], 'web');
        self::assertTrue($this->flagOf($late, 'u1', $ana));
        $late->flush();
        self::assertCount(2, $this->http->to('/v1/flags'));
        self::assertFalse($this->flagOf($late, 'u1', $ana));
    }

    public function testWithFitaDownTheCohortWaitsMoreEachTime(): void
    {
        $this->cohortFlag();
        $c = $this->client();
        $c->ready();
        $this->http->plan['/v1/flags'] = [['status' => 503], ['status' => 0], self::answer('on')];
        $times = [];
        for ($i = 0; $i < 50; $i++) {
            $before = count($this->http->to('/v1/flags'));
            $this->flagOf($c, 'u1');
            $c->endOfWork();
            if (count($this->http->to('/v1/flags')) > $before) {
                $times[] = $i / 10;
            }
            $this->clock += 0.1;
        }
        // on the failure, 1 s later and, as it failed again, 2 s later
        self::assertEqualsWithDelta([0.0, 1.0, 3.0], $times, 0.25);
        self::assertSame([1.0, 0.5, 0.5], array_column($this->http->to('/v1/flags'), 'connect'), 'after a failure, the connection is a probe');
        self::assertTrue($this->flagOf($c, 'u1'));
    }

    public function testWithoutAPersonThereIsNoCohortToAsk(): void
    {
        $this->cohortFlag();
        $c = $this->client();
        $c->ready();
        self::assertFalse($c->flag('vip', true), 'the rule exists, and the cohort does not match');
        $c->flush();
        self::assertSame([], $this->http->to('/v1/flags'));
    }

    public function testWhileAnotherPageAsksForTheCohortThisOneDoesNot(): void
    {
        $this->cohortFlag();
        $c = $this->client([], 'web');
        $c->ready();
        $other = new Store('fita_br_sec_test1234567890|http://127.0.0.1:9|production', $this->cacheDir);
        self::assertTrue($other->lock('cohorts'));
        $this->flagOf($c, 'u1');
        $c->flush();
        self::assertSame([], $this->http->to('/v1/flags'));
        $other->unlock('cohorts');
    }

    /** @return iterable<string, array{mixed}> */
    public static function brokenRules(): iterable
    {
        yield 'no list' => ['x'];
        yield 'rule that is not a map' => [[7]];
        yield 'no who' => [[['percent' => 50]]];
        yield 'who is not a map' => [[['who' => 'everybody', 'percent' => 100, 'split' => ['on' => 100]]]];
        foreach (['people', 'company', 'property', 'device', 'cohort', 'new'] as $kind) {
            yield $kind . ' without a value' => [[['who' => ['kind' => $kind], 'percent' => 100, 'split' => ['on' => 100]]]];
        }
        yield 'percentage that is not a number' => [[['who' => ['kind' => 'everyone'], 'percent' => 'half', 'split' => ['on' => 100]]]];
        yield 'empty split' => [[['who' => ['kind' => 'everyone'], 'percent' => 100, 'split' => []]]];
    }

    #[DataProvider('brokenRules')]
    public function testARuleThisSdkDoesNotUnderstandIsSkipped(mixed $rules): void
    {
        $flag = ['rules' => $rules] + FakeHttp::flag('vip');
        self::assertSame(['variant' => 'off', 'value' => 'false'], Flags::evaluate($flag, ['id' => 'u1']));
    }
}
