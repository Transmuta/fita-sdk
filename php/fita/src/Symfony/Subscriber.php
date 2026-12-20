<?php

declare(strict_types=1);

namespace FitaSh\Symfony;

use FitaSh\Client;
use FitaSh\Fita;
use Symfony\Component\EventDispatcher\EventSubscriberInterface;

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
            // before everything: the request starts without the previous one's user (in a worker)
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
        $this->client()->setRequestUser(null);
        $request = method_exists($event, 'getRequest') ? $event->getRequest() : null;
        if (is_object($request) && method_exists($request, 'getMethod')) {
            $this->client()->beginRequest($request->getMethod(), isset($request->server) ? $request->server->get('REQUEST_TIME_FLOAT') : null);
        }
        $this->tracing(static function () use ($event): void {
            $request = method_exists($event, 'getRequest') ? $event->getRequest() : null;
            $server = is_object($request) && isset($request->server) ? $request->server->all() : [];
            \FitaSh\Tracing\Tracing::startRequest(is_array($server) ? $server : []);
        });
    }

    public function onController(object $event): void
    {
        if (self::main($event)) {
            $this->person();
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
        $this->tracing(static fn () => \FitaSh\Tracing\Tracing::status($status));
    }

    public function onTerminate(object $event): void
    {
        $status = null;
        if (method_exists($event, 'getResponse')) {
            $status = (int) $event->getResponse()->getStatusCode();
        }
        $request = method_exists($event, 'getRequest') ? $event->getRequest() : null;
        if (is_object($request) && isset($request->attributes)) {
            $path = $this->routes->path($request->attributes->get('_route'));
            if ($path !== null) {
                $this->client()->requestRoute($path);
            }
        }
        $this->client()->endRequest($status);
        $this->tracing(static fn () => \FitaSh\Tracing\Tracing::endRequest($status));
        $this->client()->endOfWork(self::FLUSH_WAIT);
        $this->client()->setRequestUser(null);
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

    public function onMessageReceived(object $event): void
    {
        $this->client()->setRequestUser(null);
    }

    public function onMessageDone(object $event): void
    {
        $this->client()->endOfWork(self::FLUSH_WAIT);
        $this->client()->setRequestUser(null);
    }

    public function onMessageFailed(object $event): void
    {
        if ($this->errors && method_exists($event, 'getThrowable')) {
            $this->client()->captureUnhandled($event->getThrowable(), 'symfony_messenger');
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
        if (!class_exists(\FitaSh\Tracing\Tracing::class, false) && !class_exists(\FitaSh\Tracing\Tracing::class)) {
            return;
        }
        try {
            $fn();
        } catch (\Throwable) {
            // the request carries on without the trace
        }
    }
}
