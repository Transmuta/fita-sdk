<?php

declare(strict_types=1);

namespace FitaSh;

/**
 * The Fita SDK for PHP (https://fita.sh/docs/sdk): logs, errors, metrics, Analytics and Flags.
 *
 * ```php
 * use FitaSh\Fita;
 *
 * Fita::init(['service' => 'checkout']); // the secret key comes from FITA_KEY
 *
 * Fita::withUser($order->customerId, function () use ($order) {
 *     if (Fita::flag('free-shipping', false)) {
 *         // ...
 *     }
 *     Fita::info('charged', ['order' => $order->id]);
 * });
 * ```
 *
 * Only what ships with PHP: installing it brings in no third-party code. Traces live in the
 * `fita-sh/fita-tracing` package.
 *
 * @method static void init(array<string, mixed> $options = [])
 * @method static void debug(string|\Stringable $message, array<array-key, mixed>|\Throwable $fields = [])
 * @method static void info(string|\Stringable $message, array<array-key, mixed>|\Throwable $fields = [])
 * @method static void warn(string|\Stringable $message, array<array-key, mixed>|\Throwable $fields = [])
 * @method static void error(string|\Stringable $message, array<array-key, mixed>|\Throwable $fields = [])
 * @method static string|null captureError(mixed $error, array<array-key, mixed> $fields = [])
 * @method static void identify(string|int|null $id, array{email?: string, name?: string, company?: string, properties?: array<string, string|int|float|bool>, device?: string} $traits = [])
 * @method static void track(string $event, array<array-key, mixed> $properties = [])
 * @method static void metric(string $name, int|float $value, array<string, string|int|float|bool> $labels = [], string|null $type = null, string|null $unit = null)
 * @method static bool flag(string $name, bool $fallback)
 * @method static string variant(string $name, string $fallback)
 * @method static array<string, array{variant: string, value: string}> getAllFlags()
 * @method static array<string, array{variant: string, value: string}> getBrowserFlags()
 * @method static string toHtmlJson(mixed $value)
 * @method static mixed withUser(string|int|null $id, callable $fn, array{email?: string, name?: string, company?: string, properties?: array<string, string|int|float|bool>, device?: string} $traits = [])
 * @method static mixed withFields(array<array-key, mixed> $fields, callable $fn)
 * @method static mixed span(string $name, callable $fn, array<string, string|int|float|bool> $attributes = [])
 * @method static void heartbeat(string $slug, string $status = 'ok', float|null $duration = null)
 * @method static mixed withHeartbeat(string $slug, callable $fn)
 * @method static bool ready(float $timeout = 1.0)
 * @method static bool flush(float $timeout = 2.0)
 * @method static bool close(float $timeout = 2.0)
 */
final class Fita
{
    public const VERSION = Client::VERSION;

    private static ?Client $client = null;

    /** The client behind the static functions. */
    public static function client(): Client
    {
        return self::$client ??= new Client();
    }

    /**
     * Forwards the call to the client. The key can come in `$arguments` (in `init`), which is why it does not
     * show up in an error's backtrace.
     *
     * @param array<array-key, mixed> $arguments
     */
    public static function __callStatic(string $name, #[\SensitiveParameter] array $arguments): mixed
    {
        $client = self::client();
        if (!in_array($name, self::CALLS, true)) {
            // not even a wrong name takes the app down
            error_log('[fita] Fita::' . $name . ' does not exist, and the call was ignored.');

            return null;
        }

        // @phpstan-ignore argument.templateType, argument.templateType, argument.templateType, argument.templateType (the name is dynamic: each `T` only exists at the call site)
        return $client->{$name}(...$arguments);
    }

    /** The calls that exist here: the other ones on `Client` belong to the integrations. */
    private const CALLS = [
        'init', 'debug', 'info', 'warn', 'error', 'captureError', 'identify', 'track', 'metric', 'flag',
        'variant', 'getAllFlags', 'getBrowserFlags', 'toHtmlJson', 'withUser', 'withFields', 'span', 'heartbeat',
        'withHeartbeat', 'ready', 'flush', 'close',
    ];
}
