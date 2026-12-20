<?php

declare(strict_types=1);

namespace FitaSh\Tracing;

use OpenTelemetry\API\Trace\SpanKind;
use OpenTelemetry\API\Trace\StatusCode;
use OpenTelemetry\API\Trace\SpanInterface;
use OpenTelemetry\API\Trace\TracerInterface;
use OpenTelemetry\API\Trace\Propagation\TraceContextPropagator;
use OpenTelemetry\Context\Context;
use Psr\Http\Message\RequestInterface;

/**
 * The Guzzle middleware: each outgoing call becomes a client span, child of the span it was made in (the
 * request, the job), with the method, the URL without the password or the secrets in the query, and the
 * response code. The `traceparent` is only sent to the targets the app names (`trace_propagation_targets`, in
 * `Tracing::start` or here): outside them, the trace id does not go out.
 *
 * ```php
 * $stack = \GuzzleHttp\HandlerStack::create();
 * $stack->push(\FitaSh\Tracing\Guzzle::middleware(['api.example.com']));
 * $http = new \GuzzleHttp\Client(['handler' => $stack]);
 * ```
 *
 * On Laravel, `Http::` already gets this middleware automatically. Without `Tracing::start`, the middleware lets
 * the call through as it came. The package does not depend on Guzzle: this class only uses the PSR-7 message and
 * the promise that Guzzle returns, and is only loaded by apps that use it.
 */
final class Guzzle
{
    /**
     * The middleware, for Guzzle's `HandlerStack::push`.
     *
     * @param list<string|array{regex: string}>|null $targets the targets of the `traceparent`; without them, the
     *        ones from `Tracing::start`
     * @return \Closure(callable): \Closure
     */
    public static function middleware(?array $targets = null): \Closure
    {
        $own = $targets !== null ? Targets::parse($targets) : null;

        return static fn (callable $handler): \Closure => static function (mixed $request, array $options) use ($handler, $own): mixed {
            $state = Tracing::state();
            if ($state === null || TracingBridge::$suppressing > 0 || !$request instanceof RequestInterface) {
                return $handler($request, $options);
            }
            try {
                $span = self::start($state['tracer'], $request);
                $request = self::propagate($request, $span, $own ?? $state['targets']);
            } catch (\Throwable) {
                // without the span, the app's call goes on as it came
                return $handler($request, $options);
            }
            try {
                $promise = $handler($request, $options);
            } catch (\Throwable $error) {
                self::end($span, null, $error);

                throw $error;
            }

            return self::watch($promise, $span);
        };
    }

    private static function start(TracerInterface $tracer, RequestInterface $request): SpanInterface
    {
        $uri = $request->getUri();
        $method = strtoupper($request->getMethod());
        $attributes = ['http.request.method' => $method, 'url.full' => (string) $uri->withUserInfo('')];
        if ($uri->getHost() !== '') {
            $attributes['server.address'] = $uri->getHost();
        }
        $port = $uri->getPort() ?? ['http' => 80, 'https' => 443][strtolower($uri->getScheme())] ?? null;
        if ($port !== null) {
            $attributes['server.port'] = $port;
        }

        return $tracer->spanBuilder($method !== '' ? $method : 'HTTP')
            ->setParent(Context::getCurrent())
            ->setSpanKind(SpanKind::KIND_CLIENT)
            ->setAttributes($attributes)
            ->startSpan();
    }

    /**
     * The request with the `traceparent`, if its destination is one of the targets.
     *
     * @param list<string|array{regex: string}> $targets
     */
    private static function propagate(RequestInterface $request, SpanInterface $span, array $targets): RequestInterface
    {
        if (!Targets::match($targets, (string) $request->getUri())) {
            return $request;
        }
        $carrier = [];
        TraceContextPropagator::getInstance()->inject($carrier, null, $span->storeInContext(Context::getCurrent()));
        foreach ($carrier as $name => $value) {
            $request = $request->withHeader($name, $value);
        }

        return $request;
    }

    /** Ends the span when the response arrives, without changing what the app receives (the response or the error). */
    private static function watch(mixed $promise, SpanInterface $span): mixed
    {
        if (!is_object($promise) || !method_exists($promise, 'then')) {
            self::end($span, null, null);

            return $promise;
        }

        return $promise->then(
            static function (mixed $response) use ($span): mixed {
                self::end($span, self::status($response), null);

                return $response;
            },
            static function (mixed $reason) use ($span): mixed {
                $response = is_object($reason) && method_exists($reason, 'getResponse') ? $reason->getResponse() : null;
                self::end($span, self::status($response), $reason);
                if ($reason instanceof \Throwable) {
                    throw $reason;
                }

                return \GuzzleHttp\Promise\Create::rejectionFor($reason);
            },
        );
    }

    private static function status(mixed $response): ?int
    {
        return is_object($response) && method_exists($response, 'getStatusCode') ? (int) $response->getStatusCode() : null;
    }

    /** Closes the span: a 4xx is also an error for the caller, and with no response the error is the failure itself. */
    private static function end(SpanInterface $span, ?int $status, mixed $error): void
    {
        try {
            if ($status !== null && $status > 0) {
                $span->setAttribute('http.response.status_code', $status);
                if ($status >= 400) {
                    $span->setAttribute('error.type', (string) $status);
                    $span->setStatus(StatusCode::STATUS_ERROR);
                }
            }
            if ($error !== null && ($status === null || $status === 0)) {
                $span->setAttribute('error.type', $error instanceof \Throwable ? get_class($error) : 'error');
                TracingBridge::fail($span, $error);
            }
            $span->end();
        } catch (\Throwable) {
            // the app's call is already over: a span that did not close is not its problem
        }
    }
}
