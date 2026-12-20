<?php

declare(strict_types=1);

namespace FitaSh\Tests;

use FitaSh\Client;
use FitaSh\Monolog\Handler;
use FitaSh\Psr3Logger;
use FitaSh\Tests\Support\FakeClient;
use FitaSh\Tests\Support\FakeHttp;
use Monolog\Logger;
use Monolog\Processor\PsrLogMessageProcessor;
use PHPUnit\Framework\TestCase;

/**
 * An object the app turns into text, or passes in place of it: the password inside does not get out through any door (the
 * log, PSR-3, Monolog, the error, the event, the metric). The rule for text is in the contract.
 */
final class ObjectsTest extends TestCase
{
    use FakeClient;

    private const SECRET = 's3cret-stays-in';

    /** The log messages, after checking that the password did not go out on any route. */
    private function messages(Client $c): array
    {
        $this->sent($c);

        return array_column($this->http->items('/v1/logs'), 'message');
    }

    private function sent(Client $c): void
    {
        self::assertTrue($c->close());
        self::assertNotSame([], $this->http->requests);
        foreach ($this->http->requests as $r) {
            self::assertStringNotContainsString(self::SECRET, (string) $r['body'], $r['url']);
        }
    }

    private static function account(): \stdClass
    {
        return (object) ['password' => self::SECRET, 'id' => 7];
    }

    public function testWrittenInTheMessageAndInAField(): void
    {
        $this->http = new FakeHttp();
        $c = $this->client();
        $body = ['password' => self::SECRET, 'id' => 7, 'items' => [['token' => self::SECRET]]];
        $c->info('json ' . json_encode($body));
        $c->info('json ' . json_encode(['body' => json_encode($body)]));
        $c->info('dump ' . print_r($body, true));
        $c->info('dump ' . print_r(self::account(), true));
        $c->info('exp ' . var_export($body, true));
        $c->info('exp ' . var_export(self::account(), true));
        $c->info('url ' . http_build_query(['password' => self::SECRET, 'id' => 7]));
        $c->info('field', ['body' => json_encode($body), 'list' => [print_r($body, true)], 'object' => self::account()]);
        $messages = $this->messages($c);
        self::assertSame('json {"password":"[redacted]","id":7,"items":[{"token":"[redacted]"}]}', $messages[0]);
        self::assertSame('json {"body":"{\"password\":\"[redacted]\",\"id\":7,\"items\":[{\"token\":\"[redacted]\"}]}"}', $messages[1]);
        self::assertStringContainsString("[password] => [redacted]\n    [id] => 7", $messages[2]);
        self::assertStringContainsString("'password' => '[redacted]',\n  'id' => 7", $messages[4]);
        self::assertCount(8, $messages);
    }

    public function testAStringableInPlaceOfTheMessage(): void
    {
        $this->http = new FakeHttp();
        $c = $this->client();
        $login = new class (self::SECRET) implements \Stringable {
            public function __construct(private readonly string $password)
            {
            }

            public function __toString(): string
            {
                return 'Login(password=' . $this->password . ', id=7)';
            }
        };
        $c->info($login);
        (new Psr3Logger(null, $c))->warning($login);
        (new Psr3Logger(null, $c))->warning('body {body}', ['body' => (string) json_encode(self::account())]);
        self::assertSame(
            ['Login(password=[redacted], id=7)', 'Login(password=[redacted], id=7)', 'body {"password":"[redacted]","id":7}'],
            $this->messages($c),
        );
    }

    public function testByMonolog(): void
    {
        $this->http = new FakeHttp();
        $c = $this->client();
        $logger = new Logger('app');
        $logger->pushProcessor(new PsrLogMessageProcessor());
        $logger->pushHandler((new Handler())->useClient($c));
        $logger->info('body ' . json_encode(self::account()));
        $logger->info('body {body}', ['body' => self::account()]);
        $logger->info('body {body}', ['body' => ['my password' => self::SECRET]]);
        self::assertCount(3, $this->messages($c));
    }

    public function testInAnError(): void
    {
        $this->http = new FakeHttp();
        $c = $this->client();
        $c->captureError(new \RuntimeException('failed ' . json_encode(self::account())));
        $c->captureError(new \RuntimeException('from outside', 0, new \LogicException('failed ' . print_r(self::account(), true))));
        // in the text, a name with a space cannot be told apart from the rest: only the redaction of fields hides it
        $c->captureError(['my password' => self::SECRET, 'id' => 7]);
        $c->captureError(self::account());
        $c->error('with the error in a field', ['err' => new \LogicException('failed ' . var_export(['password' => self::SECRET], true))]);
        $this->sent($c);
        $values = [];
        foreach ($this->http->to('/api/1/envelope/') as $r) {
            $event = json_decode(explode("\n", (string) $r['body'])[2], true);
            $values[] = $event['exception']['values'][count($event['exception']['values']) - 1]['value'];
        }
        self::assertSame(
            ['failed {"password":"[redacted]","id":7}', 'from outside', '{"my password":"[redacted]","id":7}', '{"password":"[redacted]","id":7}'],
            $values,
        );
    }

    public function testInAnEventAndInAMetric(): void
    {
        $this->http = new FakeHttp();
        $c = $this->client();
        $text = (string) json_encode(self::account());
        $c->track($text, ['body' => $text]);
        $c->metric($text, 1, ['body' => $text]);
        $this->sent($c);
        self::assertNotSame([], $this->http->to('/v1/events'));
        self::assertNotSame([], $this->http->to('/v1/metrics'));
    }

    public function testTheOptionsOfRedactDecideInTheTextToo(): void
    {
        $this->http = new FakeHttp();
        $c = $this->client(['redact' => ['fields' => ['badge'], 'allow' => ['cpf']]]);
        $c->info('{"badge":"123","cpf":"456"}');
        self::assertSame(['{"badge":"[redacted]","cpf":"456"}'], $this->messages($c));
    }

    /** The cap of 200 fields is for the app's fields: the ones the SDK puts in the log are never cut. */
    public function testTheCeilingIsOfTheAppsFieldsAndNeverCutsTheLogsOwn(): void
    {
        $this->http = new FakeHttp();
        $c = $this->client(['release' => 'v9', 'service' => 'shop']);
        $c->ready();
        $fields = [];
        for ($i = 0; $i < 250; $i++) {
            $fields['field_' . $i] = $i;
        }
        $c->withUser('u_1', static function () use ($c, $fields): void {
            $c->flag('new-checkout', false);
            // a name that belongs to the SDK: the SDK wins, as always
            $c->logAs('warn', 'many', $fields + ['level' => 'from the app', 'service' => 'from the app'], 'channel');
        });
        $c->flush();
        $log = $this->http->items('/v1/logs')[0];
        $app = array_filter($log, static fn (string $k): bool => str_starts_with($k, 'field_'), ARRAY_FILTER_USE_KEY);
        $own = array_diff_key($log, $app);
        self::assertNotSame('', $own['dt']);
        unset($own['dt']);
        ksort($own);
        self::assertSame(
            ['env' => 'production', 'flag.new-checkout' => 'on', 'level' => 'warn', 'logger' => 'channel', 'message' => 'many', 'release' => 'v9', 'service' => 'shop', 'user_id' => 'u_1'],
            $own,
        );
        self::assertSame(array_slice(array_keys($fields), 0, 200), array_keys($app));
    }
}
