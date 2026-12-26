<?php

declare(strict_types=1);

namespace FitaSh\Symfony;

use FitaSh\Client;
use FitaSh\Fita;
use FitaSh\Tracing\Tracing;
use FitaSh\Tracing\Work;
use OpenTelemetry\API\Trace\SpanKind;
use Symfony\Component\EventDispatcher\EventSubscriberInterface;
use Symfony\Component\HttpFoundation\Request;
use Symfony\Component\Messenger\Event\SendMessageToTransportsEvent;
use Symfony\Component\Messenger\Event\WorkerMessageReceivedEvent;

/**
 * What the bundle listens to on Symfony: the start and end of the request, the authenticated user, the
 * unhandled error, and the end of each command and each Messenger message.
 *
 * Events are listed by name, and none is required: without Console, Security or Messenger, theirs simply
 * never arrive.
 *
 * @internal
 */
final class Subscriber implements EventSubscriberInterface
{
    private const FLUSH_WAIT = 2.0;

    private ?Client $client = null;

    /** The span of the Messenger message in progress. */
    private ?Work $work = null;

    public function __construct(private readonly Routes $routes, private readonly ?object $tokens, private readonly bool $user, private readonly bool $errors)
    {
    }

    /** Another client in place of the one from `Fita` (for tests). */
    public function useClient(Client $client): void
    {
        $this->client = $client;
    }

    private function client(): Client
    {
        return $this->client ?? Fita::client();
    }

    public static function getSubscribedEvents(): array
    {
        return [
            // before everything: the request starts without anything of the previous one (in a worker)
            'kernel.request' => ['onRequest', 4096],
            // after the firewall: the user is already in the token
            'kernel.controller' => ['onController', 0],
            // after whoever handles the error (Security, which turns it into a redirect or a 401, and the app):
            // whoever sets the response stops the event, and what gets here was handled by nobody
            'kernel.exception' => ['onException', -64],
            'kernel.response' => ['onResponse', -1024],
            'kernel.terminate' => ['onTerminate', -1024],
            'console.error' => ['onConsoleError', 0],
            'console.terminate' => ['onConsoleTerminate', -1024],
            'Symfony\Component\Security\Http\Event\LoginSuccessEvent' => ['onLogin', 0],
            'Symfony\Component\Security\Http\Event\LogoutEvent' => ['onLogout', 0],
            'Symfony\Component\Messenger\Event\SendMessageToTransportsEvent' => ['onMessageSent', 0],
            'Symfony\Component\Messenger\Event\WorkerMessageReceivedEvent' => ['onMessageReceived', 0],
            'Symfony\Component\Messenger\Event\WorkerMessageHandledEvent' => ['onMessageDone', -1024],
            'Symfony\Component\Messenger\Event\WorkerMessageFailedEvent' => ['onMessageFailed', -1024],
        ];
    }

    private static function main(object $event): bool
    {
        return !method_exists($event, 'isMainRequest') || $event->isMainRequest();
    }

    public function onRequest(object $event): void
    {
        if (!self::main($event)) {
            return;
        }
        $request = method_exists($event, 'getRequest') ? $event->getRequest() : null;
        if ($request instanceof Request) {
            $this->client()->beginRequest(
                $request->getMethod(),
                $request->server->get('REQUEST_TIME_FLOAT'),
                $request->getRequestUri(),
                $request->headers->get('User-Agent'),
            );
        }
        $this->tracing(static function () use ($event): void {
            $request = method_exists($event, 'getRequest') ? $event->getRequest() : null;
            $server = is_object($request) && isset($request->server) ? $request->server->all() : [];
            Tracing::startRequest(is_array($server) ? $server : []);
        });
    }

    public function onController(object $event): void
    {
        if (self::main($event)) {
            $this->person();
            $this->route($event);
        }
    }

    /** The route Symfony matched, as soon as it is known: an error and an event in the middle of the request carry it. */
    private function route(object $event): void
    {
        $request = method_exists($event, 'getRequest') ? $event->getRequest() : null;
        $path = $request instanceof Request ? $this->routes->path($request->attributes->get('_route')) : null;
        if ($path !== null) {
            $this->client()->requestRoute($path);
            $this->tracing(static fn () => Tracing::route($path));
        }
    }

    public function onException(object $event): void
    {
        try {
            if (!$this->errors || !method_exists($event, 'getThrowable')) {
                return;
            }
            $error = $event->getThrowable();
            if ($error instanceof \Symfony\Component\HttpKernel\Exception\HttpExceptionInterface && $error->getStatusCode() < 500) {
                // 404s and 403s are responses, not faults in the app
                return;
            }
            $this->person();
            $this->route($event);
            $this->client()->captureUnhandled($error, 'symfony');
        } catch (\Throwable) {
            // Symfony keeps handling the app's error, with or without Fita
        }
    }

    public function onResponse(object $event): void
    {
        if (!self::main($event) || !method_exists($event, 'getResponse')) {
            return;
        }
        $status = (int) $event->getResponse()->getStatusCode();
        $this->tracing(static fn () => Tracing::status($status));
    }

    public function onTerminate(object $event): void
    {
        $status = null;
        if (method_exists($event, 'getResponse')) {
            $status = (int) $event->getResponse()->getStatusCode();
        }
        // a firewall may have answered before the controller
        $this->route($event);
        $this->client()->endRequest($status);
        $this->tracing(static fn () => Tracing::endRequest($status));
        $this->client()->endOfWork(self::FLUSH_WAIT);
        $this->client()->endWork();
    }

    public function onConsoleError(object $event): void
    {
        if ($this->errors && method_exists($event, 'getError')) {
            $this->client()->captureUnhandled($event->getError(), 'symfony_console');
        }
    }

    public function onConsoleTerminate(object $event): void
    {
        $this->client()->endOfWork(self::FLUSH_WAIT);
    }

    public function onLogin(object $event): void
    {
        if ($this->user && method_exists($event, 'getUser')) {
            $this->client()->setRequestUser(self::id($event->getUser()));
        }
    }

    public function onLogout(object $event): void
    {
        $this->client()->setRequestUser(null);
    }

    /** The message carries the trace it was sent in: whoever handles it continues the same one. */
    public function onMessageSent(object $event): void
    {
        $this->tracing(static function () use ($event): void {
            $traceparent = Work::traceparent();
            if ($traceparent !== null && $event instanceof SendMessageToTransportsEvent && $event->getEnvelope()->last(TraceStamp::class) === null) {
                $event->setEnvelope($event->getEnvelope()->with(new TraceStamp($traceparent)));
            }
        });
    }

    public function onMessageReceived(object $event): void
    {
        $this->client()->beginWork();
        $this->tracing(function () use ($event): void {
            if (!$event instanceof WorkerMessageReceivedEvent) {
                return;
            }
            $envelope = $event->getEnvelope();
            $attributes = ['messaging.system' => 'symfony_messenger', 'messaging.operation.type' => 'process', 'messaging.destination.name' => $event->getReceiverName()];
            $this->work = Work::start(get_class($envelope->getMessage()), SpanKind::KIND_CONSUMER, $attributes, $envelope->last(TraceStamp::class)?->traceparent);
        });
    }

    public function onMessageDone(object $event): void
    {
        $this->work?->end();
        $this->work = null;
        $this->client()->endOfWork(self::FLUSH_WAIT);
        $this->client()->endWork();
    }

    public function onMessageFailed(object $event): void
    {
        if (method_exists($event, 'getThrowable')) {
            if ($this->errors) {
                $this->client()->captureUnhandled($event->getThrowable(), 'symfony_messenger');
            }
            $this->work?->fail($event->getThrowable());
        }
        $this->onMessageDone($event);
    }

    /** The token's user, if the app has Security and someone is authenticated. */
    private function person(): void
    {
        if (!$this->user || $this->tokens === null || !method_exists($this->tokens, 'getToken')) {
            return;
        }
        try {
            $token = $this->tokens->getToken();
            $user = is_object($token) && method_exists($token, 'getUser') ? $token->getUser() : null;
            $id = self::id($user);
            if ($id !== null) {
                $this->client()->setRequestUser($id);
            }
        } catch (\Throwable) {
            // without the user, logs and errors are sent all the same
        }
    }

    /**
     * Only the id (`getId()`): Symfony's identifier (`getUserIdentifier()`) is usually the email or the
     * username, which Fita does not send.
     */
    private static function id(mixed $user): string|int|null
    {
        if (!is_object($user) || !method_exists($user, 'getId')) {
            return null;
        }
        try {
            $id = $user->getId();
        } catch (\Throwable) {
            return null;
        }
        if (is_object($id) && method_exists($id, 'toRfc4122')) {
            // Symfony's Uuid and Ulid
            $id = $id->toRfc4122();
        } elseif ($id instanceof \Stringable) {
            $id = (string) $id;
        }

        // an id with @ is an email, which Fita does not send
        return (is_int($id) || (is_string($id) && $id !== '' && !str_contains($id, '@'))) ? $id : null;
    }

    /** @param \Closure(): void $fn */
    private function tracing(\Closure $fn): void
    {
        if (!class_exists(Tracing::class)) {
            return;
        }
        try {
            $fn();
        } catch (\Throwable) {
            // the request carries on without the trace
        }
    }
}
