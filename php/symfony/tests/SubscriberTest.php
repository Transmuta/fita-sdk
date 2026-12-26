<?php

declare(strict_types=1);

namespace FitaSh\Symfony\Tests;

use FitaSh\Client;
use FitaSh\Symfony\Routes;
use FitaSh\Symfony\Subscriber;
use FitaSh\Tests\Support\FakeHttp;
use FitaSh\Symfony\TraceStamp;
use FitaSh\Tracing\Tracing;
use PHPUnit\Framework\TestCase;
use Symfony\Component\Messenger\Envelope;
use Symfony\Component\Messenger\Event\SendMessageToTransportsEvent;
use Symfony\Component\Messenger\Event\WorkerMessageFailedEvent;
use Symfony\Component\Messenger\Event\WorkerMessageReceivedEvent;
use Symfony\Component\Messenger\Exception\HandlerFailedException;
use Symfony\Component\Messenger\Transport\Serialization\PhpSerializer;

/**
 * What the test app does not have: Messenger, a login in the middle of the request, a worker that serves several. The
 * events here have only the methods the subscriber reads, and it receives them by name.
 */
final class SubscriberTest extends TestCase
{
    private FakeHttp $http;
    private Client $client;

    protected function setUp(): void
    {
        $this->http = new FakeHttp();
        $this->client = new Client(['http' => $this->http, 'mode' => 'cli', 'writer' => static fn () => null]);
        $this->client->init([
            'key' => 'fita_br_sec_test1234567890', 'host' => 'http://127.0.0.1:9', 'cache_dir' => false, 'metrics' => 'off',
            'flush_on_exit' => false, 'php_errors' => false, 'capture_uncaught' => false,
        ]);
    }

    protected function tearDown(): void
    {
        $this->client->close(0.1);
    }

    private function subscriber(bool $user = true, bool $errors = true, ?object $tokens = null): Subscriber
    {
        $subscriber = new Subscriber(new Routes(null, sys_get_temp_dir(), true), $tokens, $user, $errors);
        $subscriber->useClient($this->client);

        return $subscriber;
    }

    private static function event(mixed $value): object
    {
        return new class ($value) {
            public function __construct(private readonly mixed $value)
            {
            }

            public function getUser(): mixed
            {
                return $this->value;
            }

            public function getThrowable(): mixed
            {
                return $this->value;
            }
        };
    }

    private static function user(mixed $id): object
    {
        return new class ($id) {
            public function __construct(private readonly mixed $id)
            {
            }

            public function getId(): mixed
            {
                return $this->id instanceof \Throwable ? throw $this->id : $this->id;
            }
        };
    }

    /** @return list<?string> */
    private function people(): array
    {
        $this->client->flush();

        return array_map(static fn (array $l): ?string => $l['user_id'] ?? null, $this->http->items('/v1/logs'));
    }

    public function testOnlyTheIdOfThePersonGoesAndNeverTheEmail(): void
    {
        $uuid = new class () {
            public function toRfc4122(): string
            {
                return '0190f0a0-0000-7000-8000-000000000001';
            }
        };
        $text = new class () implements \Stringable {
            public function __toString(): string
            {
                return 'u-9';
            }
        };
        $subscriber = $this->subscriber();
        foreach ([42, 'u-1', $uuid, $text, 'ana@example.com', '', new \LogicException('no id yet')] as $id) {
            $subscriber->onLogin(self::event(self::user($id)));
            $this->client->info('after the login');
        }
        $subscriber->onLogin(self::event(self::user(42)));
        $subscriber->onLogout(self::event(null));
        $this->client->info('after logging out');
        self::assertSame(['42', 'u-1', '0190f0a0-0000-7000-8000-000000000001', 'u-9', null, null, null, null], $this->people());
    }

    public function testWithTheUserOffNobodyIsSent(): void
    {
        $tokens = new class () {
            public function getToken(): never
            {
                throw new \LogicException('it should not ask');
            }
        };
        $subscriber = $this->subscriber(user: false, tokens: $tokens);
        $subscriber->onLogin(self::event(self::user(42)));
        $subscriber->onController(self::event(null));
        $this->client->info('hello');
        self::assertSame([null], $this->people());
        // and a Security that fails does not take the request down
        $this->subscriber(tokens: $tokens)->onController(self::event(null));
    }

    public function testEachMessageOfTheWorkerEndsWithItsErrorAndWithoutThePerson(): void
    {
        $subscriber = $this->subscriber();
        $this->client->setRequestUser(7);
        $subscriber->onMessageReceived(self::event(null));
        $this->client->info('in the message');
        $subscriber->onMessageFailed(self::event(new \RuntimeException('broke in the message')));
        self::assertSame([null], array_map(static fn (array $l): ?string => $l['user_id'] ?? null, $this->http->items('/v1/logs')), 'already sent, without waiting for the process to end');
        $event = json_decode(explode("\n", (string) $this->http->to('/api/1/envelope/')[0]['body'])[2], true);
        self::assertSame(['broke in the message', ['type' => 'symfony_messenger', 'handled' => false]], [$event['exception']['values'][0]['value'], $event['exception']['values'][0]['mechanism']]);

        $this->subscriber(errors: false)->onMessageFailed(self::event(new \RuntimeException('the app does not want it')));
        self::assertCount(1, $this->http->to('/api/1/envelope/'));
    }

    public function testAMessageContinuesTheTraceItWasSentInWithItsErrorAndItsSpan(): void
    {
        Tracing::start();
        try {
            $subscriber = $this->subscriber();
            $sent = new SendMessageToTransportsEvent(new Envelope(new \stdClass()), []);
            $subscriber->onMessageSent($sent);
            self::assertNull($sent->getEnvelope()->last(TraceStamp::class), 'outside a trace, nothing travels');

            Tracing::request(['REQUEST_METHOD' => 'POST'], static fn () => $subscriber->onMessageSent($sent));
            $envelope = (new PhpSerializer())->decode((new PhpSerializer())->encode($sent->getEnvelope()));
            $subscriber->onMessageReceived(new WorkerMessageReceivedEvent($envelope, 'async'));
            $this->client->info('in the message');
            $subscriber->onMessageFailed(new WorkerMessageFailedEvent($envelope, 'async', new HandlerFailedException($envelope, [new \RuntimeException('broke in the message')])));
        } finally {
            Tracing::shutdown();
        }
        $this->client->flush();
        $spans = [];
        foreach ($this->http->to('/v1/traces') as $r) {
            foreach (json_decode((string) $r['body'], true)['resourceSpans'] as $rs) {
                $spans += array_column($rs['scopeSpans'][0]['spans'], null, 'name');
            }
        }
        [$request, $message] = [$spans['POST'], $spans['stdClass']];
        self::assertSame([$request['traceId'], $request['spanId'], 5, 2], [$message['traceId'], $message['parentSpanId'], $message['kind'], $message['status']['code']]);
        self::assertSame($message['spanId'], $this->http->items('/v1/logs')[0]['span_id']);
        $event = json_decode(explode("\n", (string) $this->http->to('/api/1/envelope/')[0]['body'])[2], true);
        self::assertSame($message['spanId'], $event['contexts']['trace']['span_id']);
        self::assertSame(['in the message'], array_column($event['breadcrumbs']['values'], 'message'));
        self::assertContains('broke in the message', array_column($event['exception']['values'], 'value'));
    }

    public function testTheRoutesNeverBreakTheDeployNorTheRequest(): void
    {
        $broken = new class () {
            public function getRouteCollection(): never
            {
                throw new \LogicException('the routes do not load');
            }
        };
        self::assertNull((new Routes($broken, sys_get_temp_dir(), true))->path('order'));
        $dir = sys_get_temp_dir() . '/fita-test-routes-' . bin2hex(random_bytes(6));
        mkdir($dir);
        try {
            self::assertSame([], (new Routes($broken, $dir, false))->warmUp($dir));
            self::assertSame(['.', '..'], scandir($dir), 'no half-written file in the kernel cache');
        } finally {
            array_map('unlink', glob($dir . '/*') ?: []);
            rmdir($dir);
        }
        self::assertNull((new Routes($broken, $dir, false))->path('order'), 'without the cache directory, the measurement has no route');
        self::assertNull((new Routes(null, $dir, false))->path(null));
    }
}
