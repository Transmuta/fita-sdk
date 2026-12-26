<?php

declare(strict_types=1);

namespace FitaSh\Laravel;

use FitaSh\Client;
use FitaSh\Fita;
use FitaSh\Internal\Env;
use FitaSh\Internal\SettingsReader;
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
 * - an error carries its request's last steps (the logs and the `Http::` calls), the method and the route's
 *   template, never the address;
 * - measures the duration of each request (`http.server.request.duration`), by route, method and status,
 *   with traces on or off;
 * - sends what was collected in Laravel's `terminating`, after the response has been delivered, and, on
 *   Octane, queues and the scheduler, after each request, task or job, which start without anything of the
 *   previous one (user, fields, steps).
 *
 * This class extends Laravel's and is only loaded by it: the package does not depend on `illuminate/*`, and
 * outside Laravel nothing here is read.
 */
final class FitaServiceProvider extends ServiceProvider
{
    private const FLUSH_WAIT = 2.0;

    /** The `Fita::init` options that the config passes along as they are. */
    private const OPTIONS = [
        'key', 'host', 'region', 'service', 'env', 'release', 'log_level', 'sample_rate', 'batch', 'redact', 'cache_dir', 'metrics',
        'flags_interval', 'burst', 'ignore_errors', 'breadcrumbs', 'keep_properties', 'ignore_paths', 'trace_routine',
        'ignore_static_assets', 'trace_propagation_targets',
    ];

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
        self::noteCalls($events, $client);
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
        foreach (['trace_routine', 'ignore_static_assets'] as $name) {
            // a "1" from .env comes as text
            if (is_string($options[$name] ?? null)) {
                $options[$name] = SettingsReader::on($options[$name]) ?? $options[$name];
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
            $client->beginRequest(...($request instanceof \Illuminate\Http\Request
                ? [$request->getMethod(), null, $request->getRequestUri(), $request->headers->get('User-Agent')]
                : [null]));
        });
        $events->listen('Laravel\Octane\Events\RequestTerminated', $measured);
    }

    /** Each `Http::` call is one of the last steps of an error in the same request. */
    private static function noteCalls(Dispatcher $events, Client $client): void
    {
        $note = static function (mixed $event) use ($client): void {
            try {
                $request = $event->request ?? null;
                if ($request instanceof \Illuminate\Http\Client\Request) {
                    $response = $event->response ?? null;
                    $note = $client->outgoing($request->method(), $request->url());
                    if ($note !== null) {
                        $note($response instanceof \Illuminate\Http\Client\Response ? $response->status() : null);
                    }
                }
            } catch (\Throwable) {
                // the app's call is already done
            }
        };
        $events->listen(\Illuminate\Http\Client\Events\ResponseReceived::class, $note);
        $events->listen(\Illuminate\Http\Client\Events\ConnectionFailed::class, $note);
    }

    /**
     * A job's error is sent from inside the job (with its user and trace), through the same filter as the
     * handler; when the worker or the request reports the same error, it is not sent again. A task of the scheduler, the
     * same way.
     */
    private function reportJobErrors(Dispatcher $events, Client $client): void
    {
        $app = $this->app;
        $report = static function (mixed $event) use ($client, $app): void {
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
        };
        $events->listen(\Illuminate\Queue\Events\JobExceptionOccurred::class, $report);
        $events->listen(\Illuminate\Console\Events\ScheduledTaskFailed::class, $report);
    }

    /**
     * Sending. On the web, Laravel calls `terminating` after delivering the response. Octane, queues and the scheduler
     * live through many requests and jobs in the same process: each one starts from zero, and what it collected is
     * sent at its end. A job on the `sync` queue runs in the middle of a request, which goes on after it.
     */
    private function sendAfterEachWork(Dispatcher $events, Client $client): void
    {
        $send = static fn () => $client->endOfWork(self::FLUSH_WAIT);
        $this->app->terminating(function () use ($client, $send): void {
            // a Laravel that does not announce it with the Terminating event
            $client->endRequest($this->status);
            $send();
        });
        $id = static function (mixed $event): ?int {
            $work = $event->job ?? $event->task ?? null;

            return is_object($work) ? spl_object_id($work) : null;
        };
        $begin = static fn (mixed $event) => $client->beginWork($id($event));
        $end = static function (mixed $event) use ($client, $send, $id): void {
            $send();
            $client->endWork($id($event));
        };
        // a failed job says so before its exception does, and the error still needs its scope
        $events->listen(\Illuminate\Queue\Events\JobFailed::class, $send);
        foreach (['Laravel\Octane\Events\TaskReceived', \Illuminate\Queue\Events\JobProcessing::class, \Illuminate\Console\Events\ScheduledTaskStarting::class] as $name) {
            $events->listen($name, $begin);
        }
        foreach ([
            'Laravel\Octane\Events\RequestTerminated', 'Laravel\Octane\Events\TaskTerminated', 'Laravel\Octane\Events\TickTerminated',
            \Illuminate\Queue\Events\JobProcessed::class, \Illuminate\Queue\Events\JobExceptionOccurred::class,
            \Illuminate\Console\Events\ScheduledTaskFinished::class, \Illuminate\Console\Events\ScheduledTaskFailed::class,
        ] as $name) {
            $events->listen($name, $end);
        }
    }
}
