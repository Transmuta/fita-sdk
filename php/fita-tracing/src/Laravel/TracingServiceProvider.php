<?php

declare(strict_types=1);

namespace FitaSh\Tracing\Laravel;

use FitaSh\Fita;
use FitaSh\Tracing\Guzzle;
use FitaSh\Tracing\Tracing;
use FitaSh\Tracing\TracingBridge;
use Illuminate\Support\ServiceProvider;
use OpenTelemetry\API\Trace\Propagation\TraceContextPropagator;
use OpenTelemetry\API\Trace\Span;
use OpenTelemetry\API\Trace\SpanInterface;
use OpenTelemetry\API\Trace\SpanKind;
use OpenTelemetry\Context\Context;
use OpenTelemetry\Context\ScopeInterface;

/**
 * Traces on Laravel, registered automatically by package discovery when `fita-sh/fita-tracing` is installed: not a
 * single line in the app.
 *
 * - the request becomes the root span, from the moment it arrived (`REQUEST_TIME_FLOAT`), named after the route
 *   (`GET /orders/{id}`) and with the response code; on Octane, one per request;
 * - each queued job becomes a span, continuing the trace of whoever dispatched it (the `traceparent` goes in the
 *   job's payload), with an error when the job fails;
 * - each database query (Eloquent, query builder) becomes a child span, with the SQL with placeholders (`?`),
 *   never the values;
 * - `Http::` gets the Guzzle middleware: each call becomes a client span, and the `traceparent` is only sent to
 *   the `trace_propagation_targets` in the config.
 *
 * `'tracing' => false` in the `fita` config turns it off. This class extends Laravel's and is only loaded by it: the
 * package does not depend on `illuminate/*`.
 */
final class TracingServiceProvider extends ServiceProvider
{
    private const PAYLOAD_KEY = 'fita.traceparent';

    /** How many characters of a query go in the span. */
    private const MAX_SQL = 4000;

    /** @var array<int, array{span: SpanInterface, scope: ScopeInterface}> the jobs in progress, by the job object */
    private static array $jobs = [];

    /** Turns traces on, if the config allows it, and listens to what Laravel reports. */
    public function boot(): void
    {
        try {
            $config = $this->app->make('config');
            if ($config->get('fita.tracing', true) === false) {
                return;
            }
            $targets = $config->get('fita.trace_propagation_targets', []);
            Tracing::start([
                'request' => false,
                'sample_rate' => is_numeric($rate = $config->get('fita.sample_rate')) ? (float) $rate : null,
                'trace_propagation_targets' => is_array($targets) || is_string($targets) ? $targets : [],
            ]);
            if (Tracing::state() === null) {
                return;
            }
            $this->requests();
            $this->jobs();
            $this->queries();
            $this->http();
        } catch (\Throwable $error) {
            error_log('[fita] traces did not start on Laravel, and the app carries on: ' . $error->getMessage());
        }
    }

    /** Each request becomes the root span, with the route template and the response code. */
    private function requests(): void
    {
        $events = $this->app->make('events');
        if (!in_array(PHP_SAPI, ['cli', 'phpdbg', 'embed'], true) && !self::octane()) {
            // after the whole app has booted (Fita running, the sampling fraction read), starting at the moment
            // the request arrived; it ends with the process, with the response code
            $this->app->booted(static fn () => Tracing::startRequest($_SERVER));
        }
        $events->listen(\Illuminate\Routing\Events\RouteMatched::class, static function (mixed $event): void {
            $route = $event->route ?? null;
            if (is_object($route) && method_exists($route, 'uri')) {
                Tracing::route((string) $route->uri());
            }
        });
        $events->listen(\Illuminate\Foundation\Http\Events\RequestHandled::class, static function (mixed $event): void {
            $status = self::status($event->response ?? null);
            if ($status !== null) {
                Tracing::status($status);
            }
        });
        $events->listen('Laravel\Octane\Events\RequestReceived', static function (mixed $event): void {
            $request = $event->request ?? null;
            $server = is_object($request) && isset($request->server) && is_object($request->server) && method_exists($request->server, 'all') ? $request->server->all() : [];
            Tracing::startRequest(is_array($server) ? $server : []);
        });
        $events->listen('Laravel\Octane\Events\RequestTerminated', static function (mixed $event): void {
            Tracing::endRequest(self::status($event->response ?? null));
            Fita::flush();
        });
    }

    private static function status(mixed $response): ?int
    {
        return is_object($response) && method_exists($response, 'getStatusCode') ? (int) $response->getStatusCode() : null;
    }

    /** Each job becomes a span, which continues the trace of whoever dispatched it. */
    private function jobs(): void
    {
        // whoever dispatches puts the trace in the payload, and the job continues the same trace
        \Illuminate\Queue\Queue::createPayloadUsing(static fn (): array => self::payload());
        $events = $this->app->make('events');
        $events->listen(\Illuminate\Queue\Events\JobProcessing::class, static fn (mixed $event) => self::startJob($event));
        // The job ends when it finishes (JobProcessed) or on the exception (JobExceptionOccurred, which
        // comes after the failure in a worker and before it in the sync queue). Fita has already sent the
        // error, linked to this span, in a listener of the same event that runs before this one.
        $events->listen(\Illuminate\Queue\Events\JobProcessed::class, static fn (mixed $event) => self::endJob($event));
        $events->listen(\Illuminate\Queue\Events\JobExceptionOccurred::class, static fn (mixed $event) => self::endJob($event));
        $events->listen(\Illuminate\Queue\Events\JobFailed::class, static function (mixed $event): void {
            $job = is_object($event->job ?? null) ? (self::$jobs[spl_object_id($event->job)] ?? null) : null;
            if ($job !== null) {
                self::failJob($job['span'], $event->exception ?? null);
            }
        });
    }

    /**
     * What goes as an extra in the payload of the job being dispatched.
     *
     * @return array<string, string>
     */
    private static function payload(): array
    {
        try {
            if (!Span::getCurrent()->getContext()->isValid()) {
                return [];
            }
            $carrier = [];
            TraceContextPropagator::getInstance()->inject($carrier);

            return isset($carrier['traceparent']) ? [self::PAYLOAD_KEY => $carrier['traceparent']] : [];
        } catch (\Throwable) {
            return [];
        }
    }

    private static function startJob(mixed $event): void
    {
        $state = Tracing::state();
        $job = $event->job ?? null;
        if ($state === null || !is_object($job)) {
            return;
        }
        try {
            $payload = method_exists($job, 'payload') ? $job->payload() : [];
            $parent = is_string($payload[self::PAYLOAD_KEY] ?? null)
                ? TraceContextPropagator::getInstance()->extract(['traceparent' => $payload[self::PAYLOAD_KEY]])
                : Context::getCurrent();
            $name = method_exists($job, 'resolveName') ? (string) $job->resolveName() : 'job';
            $attributes = ['messaging.system' => 'laravel', 'messaging.operation.type' => 'process'];
            if (method_exists($job, 'getQueue') && is_string($q = $job->getQueue()) && $q !== '') {
                $attributes['messaging.destination.name'] = $q;
            }
            if (is_string($event->connectionName ?? null)) {
                $attributes['laravel.queue.connection'] = $event->connectionName;
            }
            if (method_exists($job, 'attempts')) {
                $attributes['laravel.queue.attempts'] = (int) $job->attempts();
            }
            $span = $state['tracer']->spanBuilder($name !== '' ? $name : 'job')
                ->setParent($parent)
                ->setSpanKind(SpanKind::KIND_CONSUMER)
                ->setAttributes($attributes)
                ->startSpan();
            self::$jobs[spl_object_id($job)] = ['span' => $span, 'scope' => $span->activate()];
        } catch (\Throwable) {
            // the job runs without the span
        }
    }

    private static function endJob(mixed $event): void
    {
        $id = is_object($event->job ?? null) ? spl_object_id($event->job) : null;
        $job = $id !== null ? (self::$jobs[$id] ?? null) : null;
        if ($job === null) {
            return;
        }
        unset(self::$jobs[$id]);
        try {
            self::failJob($job['span'], $event->exception ?? null);
            $job['scope']->detach();
            $job['span']->end();
        } catch (\Throwable) {
            // the job is already over, and a span that did not close is not its problem
        }
        // the job's span goes out together with the rest of what the job collected
        Fita::flush();
    }

    private static function failJob(SpanInterface $span, mixed $error): void
    {
        if ($error instanceof \Throwable) {
            $span->setAttribute('error.type', get_class($error));
            TracingBridge::fail($span, $error);
        }
    }

    /** Each database query becomes a child span, which is created already ended: the event comes after it. */
    private function queries(): void
    {
        $this->app->make('events')->listen(\Illuminate\Database\Events\QueryExecuted::class, static function (mixed $event): void {
            $state = Tracing::state();
            // only inside a request or a job: a loose query in a command does not become a trace
            if ($state === null || TracingBridge::$suppressing > 0 || !Span::getCurrent()->isRecording()) {
                return;
            }
            try {
                $sql = is_string($event->sql ?? null) ? $event->sql : '';
                $ms = is_numeric($event->time ?? null) ? (float) $event->time : 0.0;
                $end = (int) round(microtime(true) * 1e9);
                $operation = strtoupper((string) strtok(ltrim($sql), " \n\t("));
                $connection = $event->connection ?? null;
                $attributes = ['db.query.text' => mb_substr($sql, 0, self::MAX_SQL)];
                if (is_object($connection) && method_exists($connection, 'getDriverName')) {
                    $attributes['db.system.name'] = (string) $connection->getDriverName();
                }
                if (is_string($event->connectionName ?? null)) {
                    $attributes['db.namespace'] = $event->connectionName;
                }
                if ($operation !== '') {
                    $attributes['db.operation.name'] = $operation;
                }
                $state['tracer']->spanBuilder($operation !== '' ? $operation : 'query')
                    ->setSpanKind(SpanKind::KIND_CLIENT)
                    ->setStartTimestamp($end - (int) round($ms * 1e6))
                    ->setAttributes($attributes)
                    ->startSpan()
                    ->end($end);
            } catch (\Throwable) {
                // the query has already run: without its span, the app carries on
            }
        });
    }

    /** `Http::` gets the Guzzle middleware. */
    private function http(): void
    {
        $factory = $this->app->make(\Illuminate\Http\Client\Factory::class);
        if (is_object($factory) && method_exists($factory, 'globalMiddleware')) {
            $factory->globalMiddleware(Guzzle::middleware());
        }
    }

    /** Octane says it is running through this variable, and serves many requests in the same process. */
    private static function octane(): bool
    {
        foreach ([getenv('LARAVEL_OCTANE'), $_ENV['LARAVEL_OCTANE'] ?? null, $_SERVER['LARAVEL_OCTANE'] ?? null] as $v) {
            if ($v !== false && $v !== null && $v !== '' && $v !== '0') {
                return true;
            }
        }

        return false;
    }
}
