<?php

declare(strict_types=1);

namespace FitaSh\Laravel;

use FitaSh\Client;
use FitaSh\Fita;
use FitaSh\Internal\Env;
use FitaSh\Monolog\Handler;
use Illuminate\Contracts\Debug\ExceptionHandler;
use Illuminate\Contracts\Events\Dispatcher;
use Illuminate\Support\ServiceProvider;

/**
 * Fita on Laravel, registered automatically by package discovery (`extra.laravel.providers` in
 * composer.json): all you need is `FITA_KEY` in `.env`.
 *
 * - starts the SDK with the `fita` config (config/fita.php, which reads `.env`);
 * - adds the `fita` log channel to the stack (`logging.channels.stack`, the one from `LOG_STACK`), and
 *   `Log::` keeps writing to the file too;
 * - sends the errors that Laravel's exception handler reports (with the same `dontReport` filter), only
 *   once, even if the app also called `Fita::captureError`;
 * - sends a job's error from inside the job (with its user and trace), only once, even if the worker or the
 *   request that dispatched it reports it again;
 * - attaches the authenticated user (the `Authenticated` event, with no extra query, id only) to the logs,
 *   errors and flags for the rest of the request; `'user' => false` turns it off, and the code's
 *   `Fita::withUser` wins over it;
 * - measures the duration of each request (`http.server.request.duration`), by route, method and status,
 *   with traces on or off;
 * - sends what was collected in Laravel's `terminating`, after the response has been delivered, and, on
 *   Octane and queues, after each request, task or job.
 *
 * This class extends Laravel's and is only loaded by it: the package does not depend on `illuminate/*`, and
 * outside Laravel nothing here is read.
 */
final class FitaServiceProvider extends ServiceProvider
{
    private const FLUSH_WAIT = 2.0;

    /** The `Fita::init` options that the config passes along as they are. */
    private const OPTIONS = ['key', 'host', 'region', 'service', 'env', 'release', 'log_level', 'sample_rate', 'batch', 'redact', 'cache_dir', 'metrics'];

    /** The status of the last response, for the request measurement. */
    private ?int $status = null;

    /** The config and the log channel, before any provider boots. */
    public function register(): void
    {
        $this->mergeConfigFrom(dirname(__DIR__, 2) . '/config/fita.php', 'fita');
        $config = $this->app->make('config');
        if ($config->get('fita.logs', true) === false) {
            return;
        }
        if (!$config->has('logging.channels.fita')) {
            $config->set('logging.channels.fita', [
                'driver' => 'monolog',
                'handler' => Handler::class,
                'level' => 'debug',
            ]);
        }
        $stack = $config->get('logging.channels.stack.channels');
        if (is_array($stack) && !in_array('fita', $stack, true)) {
            $stack[] = 'fita';
            $config->set('logging.channels.stack.channels', $stack);
        }
    }

    /** Starts the SDK and listens to what Laravel reports. */
    public function boot(): void
    {
        if ($this->app->runningInConsole()) {
            $this->publishes([dirname(__DIR__, 2) . '/config/fita.php' => $this->app->configPath('fita.php')], 'fita-config');
        }
        $config = (array) $this->app->make('config')->get('fita', []);
        Fita::init($this->options($config));
        $client = Fita::client();
        $events = $this->app->make('events');
        $errors = ($config['errors'] ?? true) !== false;
        // listeners of the same event run in the order they are added: the duration before the send, and the
        // job's error before its end
        if ($errors) {
            $this->reportErrors($client);
        }
        if (($config['user'] ?? true) !== false) {
            self::followUser($events, $client);
        }
        $this->measureRequests($events, $client);
        if ($errors) {
            $this->reportJobErrors($events, $client);
        }
        $this->sendAfterEachWork($events, $client);
    }

    /**
     * The `Fita::init` options, from the config.
     *
     * @param array<array-key, mixed> $config
     * @return array<string, mixed>
     */
    private function options(array $config): array
    {
        $options = [];
        foreach (self::OPTIONS as $name) {
            if (!in_array($config[$name] ?? null, [null, '', []], true)) {
                $options[$name] = $config[$name];
            }
        }
        // The service: FITA_SERVICE (or the config), OTEL_SERVICE_NAME, and only then APP_NAME, if the app
        // changed the "Laravel" that comes in every new app's .env (the SDK still tries composer.json).
        if (!isset($options['service']) && Env::get('OTEL_SERVICE_NAME') === null) {
            $name = $this->app->make('config')->get('app.name');
            if (is_string($name) && trim($name) !== '' && strtolower(trim($name)) !== 'laravel') {
                $options['service'] = trim($name);
            }
        }
        // Laravel already takes care of PHP warnings (they become ErrorException or go to the deprecations
        // channel) and of unhandled and fatal errors (HandleExceptions, which calls the exception handler):
        // errors get here through `reportable`, not through a second handler from the SDK.
        $options['php_errors'] = false;
        $options['capture_uncaught'] = false;

        return $options;
    }

    /** The errors that Laravel's exception handler reports. */
    private function reportErrors(Client $client): void
    {
        $this->callAfterResolving(ExceptionHandler::class, static function (mixed $handler) use ($client): void {
            // the app may have a handler that is not Laravel's, without `reportable`
            if (is_object($handler) && method_exists($handler, 'reportable')) {
                $handler->reportable(static function (\Throwable $error) use ($client): void {
                    $client->captureUnhandled($error, 'laravel');
                });
            }
        });
    }

    /** The authenticated user holds for the rest of the request. */
    private static function followUser(Dispatcher $events, Client $client): void
    {
        $events->listen(\Illuminate\Auth\Events\Authenticated::class, static function (mixed $event) use ($client): void {
            $user = $event->user ?? null;
            if (is_object($user) && method_exists($user, 'getAuthIdentifier')) {
                $id = $user->getAuthIdentifier();
                // only the id: an app that identifies by email (getAuthIdentifierName) does not send the user
                $client->setRequestUser(is_int($id) || (is_string($id) && !str_contains($id, '@')) ? $id : null);
            }
        });
        $events->listen(\Illuminate\Auth\Events\Logout::class, static fn () => $client->setRequestUser(null));
    }

    /**
     * The request duration: the route is the template (`/orders/{id}`), and the end is the delivered response,
     * before whatever the app left for after it.
     */
    private function measureRequests(Dispatcher $events, Client $client): void
    {
        $events->listen(\Illuminate\Routing\Events\RouteMatched::class, static function (mixed $event) use ($client): void {
            $route = $event->route ?? null;
            if (is_object($route) && method_exists($route, 'uri')) {
                $client->requestRoute('/' . ltrim((string) $route->uri(), '/'));
            }
        });
        $events->listen(\Illuminate\Foundation\Http\Events\RequestHandled::class, function (mixed $event): void {
            $response = $event->response ?? null;
            $this->status = is_object($response) && method_exists($response, 'getStatusCode') ? (int) $response->getStatusCode() : null;
        });
        $measured = fn () => $client->endRequest($this->status);
        $events->listen('Illuminate\Foundation\Events\Terminating', $measured);
        $events->listen('Laravel\Octane\Events\RequestReceived', function (mixed $event) use ($client): void {
            $this->status = null;
            $request = $event->request ?? null;
            $client->beginRequest(is_object($request) && method_exists($request, 'getMethod') ? $request->getMethod() : null);
        });
        $events->listen('Laravel\Octane\Events\RequestTerminated', $measured);
    }

    /**
     * A job's error is sent from inside the job (with its user and trace), through the same filter as the
     * handler; when the worker or the request reports the same error, it is not sent again.
     */
    private function reportJobErrors(Dispatcher $events, Client $client): void
    {
        $app = $this->app;
        $events->listen(\Illuminate\Queue\Events\JobExceptionOccurred::class, static function (mixed $event) use ($client, $app): void {
            $error = $event->exception ?? null;
            if (!$error instanceof \Throwable) {
                return;
            }
            try {
                $handler = $app->make(ExceptionHandler::class);
                if (is_object($handler) && method_exists($handler, 'shouldReport') && !$handler->shouldReport($error)) {
                    return;
                }
            } catch (\Throwable) {
                // without knowing whether the app wants this error reported, it is not sent from here
                return;
            }
            $client->captureUnhandled($error, 'laravel');
        });
    }

    /**
     * Sending. On the web, Laravel calls `terminating` after delivering the response. Octane and queues live
     * through many requests and jobs in the same process: each one starts without the previous one's user, and
     * what it collected is sent at its end.
     */
    private function sendAfterEachWork(Dispatcher $events, Client $client): void
    {
        $begin = static fn () => $client->setRequestUser(null);
        $end = static function () use ($client): void {
            $client->endOfWork(self::FLUSH_WAIT);
            $client->setRequestUser(null);
        };
        $this->app->terminating(function () use ($client, $end): void {
            // a Laravel that does not announce it with the Terminating event
            $client->endRequest($this->status);
            $end();
        });
        foreach (['Laravel\Octane\Events\RequestReceived', 'Laravel\Octane\Events\TaskReceived', \Illuminate\Queue\Events\JobProcessing::class] as $name) {
            $events->listen($name, $begin);
        }
        foreach ([
            'Laravel\Octane\Events\RequestTerminated', 'Laravel\Octane\Events\TaskTerminated', 'Laravel\Octane\Events\TickTerminated',
            \Illuminate\Queue\Events\JobProcessed::class, \Illuminate\Queue\Events\JobFailed::class,
        ] as $name) {
            $events->listen($name, $end);
        }
    }
}
