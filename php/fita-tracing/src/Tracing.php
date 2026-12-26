<?php

declare(strict_types=1);

namespace FitaSh\Tracing;

use FitaSh\Internal\Bridge;
use OpenTelemetry\API\Globals;
use OpenTelemetry\API\Trace\NoopTracerProvider;
use OpenTelemetry\API\Trace\Propagation\TraceContextPropagator;
use OpenTelemetry\API\Trace\SpanInterface;
use OpenTelemetry\API\Trace\SpanKind;
use OpenTelemetry\API\Trace\StatusCode;
use OpenTelemetry\API\Trace\TracerInterface;
use OpenTelemetry\Context\ScopeInterface;
use OpenTelemetry\SDK\Resource\ResourceInfoFactory;
use OpenTelemetry\SDK\Sdk;
use OpenTelemetry\SDK\Trace\ReadableSpanInterface;
use OpenTelemetry\SDK\Trace\TracerProvider;

/**
 * Traces for the Fita SDK, through OpenTelemetry (`fita-sh/fita-tracing`).
 *
 * ```php
 * use FitaSh\Fita;
 * use FitaSh\Tracing\Tracing;
 *
 * Fita::init(['sample_rate' => 0.1]);
 * Tracing::start();   // on the web, the whole request becomes a trace
 * ```
 *
 * Each trace is sampled with the fraction in effect when it starts: with `start` before `init`, the one from `init`
 * only applies to traces that start after it (`FITA_SAMPLE_RATE` always applies).
 *
 * On the web (PHP-FPM, mod_php, `php -S`), `start` opens the request span from `$_SERVER` (with the caller's
 * `traceparent`), and the main package closes that span at the end of the request, with the response code. Inside it,
 * logs and errors carry the `trace_id`, and the span carries the user from `withUser` (`enduser.id`) and the variant
 * of each flag that was evaluated (`flag.<name>`). This works without the PECL `opentelemetry` extension; with it,
 * OpenTelemetry's automatic instrumentations (database, curl, framework) become children of the same span. In a worker
 * (Octane, RoadRunner, a queue), each request or task becomes a span through `Tracing::request`.
 *
 * Spans go out through the main package's queue, key and redaction, with no second network path, and the SDK's own
 * sending runs outside tracing. An app that already has its own OpenTelemetry adds Fita's `SpanProcessor` to its
 * `TracerProvider`, and `start` uses the app's. No fault in here reaches the app: whatever goes wrong becomes a
 * warning, and the app carries on without traces.
 */
final class Tracing
{
    public const VERSION = '0.1.0';
    private const SCOPE = 'fita-sh/fita-tracing';

    private static ?Tracing $started = null;

    private ?SpanInterface $requestSpan = null;
    private ?ScopeInterface $requestScope = null;
    private ?int $requestStatus = null;

    /** @var list<string|array{regex: string}>|null who gets the `traceparent`, once `Fita::init` has said */
    private ?array $targets = null;

    /** What `start` was given. */
    private mixed $ownTargets = null;

    private function __construct(
        private readonly TracerInterface $tracer,
        private readonly SpanProcessor $processor,
        private ?ScopeInterface $globalScope,
        private readonly ?TracerProvider $ownProvider,
    ) {
    }

    /**
     * Turns tracing on. `sample_rate` is the fraction of requests that become traces (`0.1` = 10%);
     * `FITA_SAMPLE_RATE` and the one from `Fita::init` win over it, and with none set it is 1. A request with an error is
     * always sent in full. `request => false` does not open the request span on the web (the framework integration
     * opens it). `trace_propagation_targets` are the hosts that receive the `traceparent` in outgoing calls (see
     * `Guzzle`); `FITA_TRACE_PROPAGATION_TARGETS` and the ones from `Fita::init` win over it. Calling it again does
     * nothing.
     *
     * @param array{sample_rate?: float|int|null, request?: bool, trace_propagation_targets?: string|array<array-key, mixed>|null} $options
     */
    public static function start(array $options = []): void
    {
        if (self::$started !== null) {
            return;
        }
        try {
            $rateOption = $options['sample_rate'] ?? null;
            $current = Globals::tracerProvider();
            $own = null;
            $scope = null;
            if (!$current instanceof NoopTracerProvider) {
                // the app has already set up its own OpenTelemetry: Fita joins it as one more processor
                if (SpanProcessor::$instance === null) {
                    self::warn('the app already has a TracerProvider: add new FitaSh\\Tracing\\SpanProcessor() to it, so that its spans reach Fita.');
                }
                $processor = SpanProcessor::$instance ?? new SpanProcessor();
                $provider = $current;
            } else {
                $processor = new SpanProcessor();
                $own = new TracerProvider(
                    [$processor],
                    new Sampler(static fn (): float => self::rate($rateOption)),
                    ResourceInfoFactory::emptyResource(),
                );
                $scope = Sdk::builder()
                    ->setTracerProvider($own)
                    ->setPropagator(TraceContextPropagator::getInstance())
                    ->buildAndRegisterGlobal();
                $provider = $own;
            }
            $self = new self($provider->getTracer(self::SCOPE, self::VERSION), $processor, $scope, $own);
            $self->ownTargets = $options['trace_propagation_targets'] ?? null;
            self::$started = $self;
            Bridge::$tracing = new TracingBridge($processor, $self->tracer, static function (bool $ending) use ($self): void {
                if ($ending) {
                    $self->endRequestSpan();
                    $self->detachGlobal();
                }
            });
            if (($options['request'] ?? self::web()) === true && self::web()) {
                $self->beginRequest($_SERVER);
            }
        } catch (\Throwable $error) {
            self::warn('traces did not start, and the app carries on: ' . $error->getMessage());
        }
    }

    /**
     * Runs `$fn` inside the span of a request (in a worker, which serves several in the same process). `$server` has the
     * shape of `$_SERVER` (`REQUEST_METHOD`, `REQUEST_URI`, `HTTP_TRACEPARENT`…). If `$fn` returns a PSR-7 response, its
     * code goes on the span. An error from `$fn` belongs to the app, and reaches it, marked on the span.
     *
     * @template T
     * @param array<string, mixed> $server
     * @param callable(): T $fn
     * @return T
     */
    public static function request(array $server, callable $fn): mixed
    {
        $self = self::$started;
        $span = null;
        $scope = null;
        if ($self !== null) {
            try {
                $span = $self->serverSpan($server);
                $scope = $span->activate();
            } catch (\Throwable) {
                $span = null;
            }
        }
        try {
            $result = $fn();
            if ($span !== null && is_object($result) && method_exists($result, 'getStatusCode')) {
                try {
                    self::markStatus($span, (int) $result->getStatusCode());
                } catch (\Throwable) {
                    // the span goes without the code, and the response is the app's
                }
            }

            return $result;
        } catch (\Throwable $error) {
            if ($span !== null) {
                TracingBridge::fail($span, $error);
            }

            throw $error;
        } finally {
            try {
                $scope?->detach();
                $span?->end();
            } catch (\Throwable) {
                // the app's response is already done: a span that did not close is not its problem
            }
        }
    }

    /**
     * Opens the request span (what `start` opens by itself on the web), for a framework integration that turns traces on
     * after booting, or that serves several requests in the same process (Octane). `$server` has the shape of
     * `$_SERVER`; it starts at `REQUEST_TIME_FLOAT`, when that exists. If a request span is already open, it does
     * nothing.
     *
     * @param array<string, mixed> $server
     */
    public static function startRequest(array $server): void
    {
        $self = self::$started;
        if ($self !== null && $self->requestSpan === null) {
            $self->beginRequest($server);
        }
    }

    /**
     * Closes the request span with the response code (without it, `http_response_code()`). What was collected goes out on
     * the next `Fita::flush`.
     */
    public static function endRequest(?int $status = null): void
    {
        $self = self::$started;
        if ($self === null) {
            return;
        }
        if ($status !== null) {
            $self->requestStatus = $status;
        }
        $self->endRequestSpan();
    }

    /** The request's response code, which goes on the span when it ends. */
    public static function status(int $status): void
    {
        if (self::$started !== null) {
            self::$started->requestStatus = $status;
        }
    }

    /**
     * The request's route template (`/orders/{id}`), which names the span (`GET /orders/{id}`) and goes in
     * `http.route`: it is what groups the requests of the same route in Fita.
     */
    public static function route(string $template): void
    {
        $span = self::$started?->requestSpan;
        if ($span === null || $template === '') {
            return;
        }
        try {
            $template = '/' . ltrim($template, '/');
            $method = $span instanceof ReadableSpanInterface ? (string) ($span->toSpanData()->getAttributes()->get('http.request.method') ?? '') : '';
            $span->setAttribute('http.route', $template);
            $span->updateName($method !== '' ? $method . ' ' . $template : $template);
        } catch (\Throwable) {
            // the span keeps the name it already had
        }
    }

    /**
     * Fita's tracer and the `traceparent` targets, for the integrations (Guzzle, Laravel). `null` without `start`.
     *
     * @internal
     *
     * @return array{tracer: TracerInterface, targets: list<string|array{regex: string}>}|null
     */
    public static function state(): ?array
    {
        $self = self::$started;

        return $self === null ? null : ['tracer' => $self->tracer, 'targets' => $self->targets()];
    }

    /** @return list<string|array{regex: string}> */
    private function targets(): array
    {
        if ($this->targets !== null) {
            return $this->targets;
        }
        $sink = Bridge::$sink;
        $env = getenv('FITA_TRACE_PROPAGATION_TARGETS');
        $targets = Targets::parse($sink?->propagationTargets() ?? (is_string($env) && trim($env) !== '' ? $env : $this->ownTargets));
        if ($sink !== null) {
            $this->targets = $targets;
        }

        return $targets;
    }

    private static function web(): bool
    {
        return !in_array(PHP_SAPI, ['cli', 'phpdbg', 'embed'], true);
    }

    /** Ends the request span, delivers what is left and turns tracing off. */
    public static function shutdown(): void
    {
        $self = self::$started;
        if ($self === null) {
            return;
        }
        try {
            $self->endRequestSpan();
            $self->processor->flushWaiting();
            $self->processor->enabled = false;
            $self->ownProvider?->shutdown();
            $self->detachGlobal();
        } catch (\Throwable) {
            // turning off must not take down an app that is ending
        }
        if (Bridge::$tracing instanceof TracingBridge) {
            Bridge::$tracing = null;
        }
        self::$started = null;
    }

    /**
     * The sampling fraction, at the time of each trace: `FITA_SAMPLE_RATE`, the one from `Fita::init`, the one from
     * `Tracing::start`, or 1.
     */
    private static function rate(mixed $option): float
    {
        $raw = getenv('FITA_SAMPLE_RATE');
        $fromInit = null;
        try {
            $fromInit = Bridge::$sink?->resource()['sample_rate'] ?? null;
        } catch (\Throwable) {
            // without the fraction from init, the next one in order is used
        }
        $rate = 1.0;
        if (is_string($raw) && trim($raw) !== '' && is_numeric(trim($raw))) {
            $rate = (float) trim($raw);
        } elseif (is_int($fromInit) || is_float($fromInit)) {
            $rate = (float) $fromInit;
        } elseif (is_int($option) || is_float($option) || (is_string($option) && is_numeric($option))) {
            $rate = (float) $option;
        }
        if (!is_finite($rate)) {
            $rate = 1.0;
        }

        return min(1.0, max(0.0, $rate));
    }

    private static function warn(string $message): void
    {
        try {
            error_log('[fita] ' . $message);
        } catch (\Throwable) {
            // not even the warning takes the app down
        }
    }

    /** @param array<string, mixed> $server */
    private function beginRequest(array $server): void
    {
        try {
            $this->requestStatus = null;
            $this->requestSpan = $this->serverSpan($server, true);
            $this->requestScope = $this->requestSpan->activate();
        } catch (\Throwable) {
            $this->requestSpan = null;
            $this->requestScope = null;
        }
    }

    private function endRequestSpan(): void
    {
        $span = $this->requestSpan;
        if ($span === null) {
            return;
        }
        $this->requestSpan = null;
        try {
            $code = $this->requestStatus ?? http_response_code();
            $this->requestStatus = null;
            if (is_int($code) && $code > 0) {
                self::markStatus($span, $code);
            }
            $this->requestScope?->detach();
        } catch (\Throwable) {
            // the span still has to close, below
        }
        $this->requestScope = null;
        try {
            $span->end();
        } catch (\Throwable) {
            // the request is already over
        }
    }

    private function detachGlobal(): void
    {
        try {
            $this->globalScope?->detach();
        } catch (\Throwable) {
            // the global scope goes away with the process
        }
        $this->globalScope = null;
    }

    private static function markStatus(SpanInterface $span, int $code): void
    {
        $span->setAttribute('http.response.status_code', $code);
        $unset = !$span instanceof ReadableSpanInterface || $span->toSpanData()->getStatus()->getCode() === StatusCode::STATUS_UNSET;
        if ($code >= 500 && $unset) {
            $span->setStatus(StatusCode::STATUS_ERROR);
        }
    }

    /** @param array<string, mixed> $server */
    private function serverSpan(array $server, bool $fromStart = false): SpanInterface
    {
        $carrier = [];
        foreach ($server as $k => $v) {
            if (is_string($k) && str_starts_with($k, 'HTTP_') && is_string($v)) {
                $carrier[strtolower(str_replace('_', '-', substr($k, 5)))] = $v;
            }
        }
        $attributes = self::attributes($server);
        $builder = $this->tracer->spanBuilder($attributes['http.request.method'])
            ->setParent(TraceContextPropagator::getInstance()->extract($carrier))
            ->setSpanKind(SpanKind::KIND_SERVER)
            ->setAttributes($attributes);
        // a span opened after the start (the framework has already booted) begins when the request arrived
        $began = $server['REQUEST_TIME_FLOAT'] ?? null;
        if ($fromStart && is_float($began) && $began > 0 && $began <= microtime(true) && $began > microtime(true) - 300) {
            $builder->setStartTimestamp((int) round($began * 1e9));
        }

        return $builder->startSpan();
    }

    /**
     * What `$_SERVER` says about the request, under OpenTelemetry names.
     *
     * @param array<string, mixed> $server
     * @return array{'http.request.method': non-empty-string, ...}
     */
    private static function attributes(array $server): array
    {
        $method = $server['REQUEST_METHOD'] ?? null;
        $method = is_string($method) && $method !== '' ? $method : 'GET';
        $uri = is_string($server['REQUEST_URI'] ?? null) ? $server['REQUEST_URI'] : '/';
        $path = (string) (parse_url($uri, PHP_URL_PATH) ?: '/');
        $query = parse_url($uri, PHP_URL_QUERY);
        $https = !empty($server['HTTPS']) && $server['HTTPS'] !== 'off';
        $attributes = [
            'http.request.method' => $method,
            'url.path' => $path,
            'url.scheme' => $https ? 'https' : 'http',
        ];
        if (is_string($query) && $query !== '') {
            $attributes['url.query'] = $query;
        }
        $host = $server['HTTP_HOST'] ?? $server['SERVER_NAME'] ?? null;
        if (is_string($host) && $host !== '') {
            $address = $host;
            $port = null;
            if (preg_match('/^(\[[^\]]+\]|[^:]+)(?::(\d+))?$/', $host, $m) === 1) {
                $address = trim($m[1], '[]');
                $port = isset($m[2]) ? (int) $m[2] : null;
            }
            $attributes['server.address'] = $address;
            $port ??= is_numeric($server['SERVER_PORT'] ?? null) ? (int) $server['SERVER_PORT'] : null;
            if ($port !== null) {
                $attributes['server.port'] = $port;
            }
        }
        if (is_string($server['REMOTE_ADDR'] ?? null)) {
            $attributes['client.address'] = $server['REMOTE_ADDR'];
        }
        if (is_string($server['HTTP_USER_AGENT'] ?? null)) {
            $attributes['user_agent.original'] = $server['HTTP_USER_AGENT'];
        }
        $protocol = is_string($server['SERVER_PROTOCOL'] ?? null) ? $server['SERVER_PROTOCOL'] : '';
        if (str_starts_with($protocol, 'HTTP/')) {
            $attributes['network.protocol.version'] = substr($protocol, 5);
        }

        return $attributes;
    }
}
