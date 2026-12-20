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
 * @method static void debug(string|\Stringable $message, array<array-key, mixed> $fields = [])
 * @method static void info(string|\Stringable $message, array<array-key, mixed> $fields = [])
 * @method static void warn(string|\Stringable $message, array<array-key, mixed> $fields = [])
 * @method static void error(string|\Stringable $message, array<array-key, mixed> $fields = [])
 * @method static string|null captureError(mixed $error, array<array-key, mixed> $fields = [])
 * @method static void identify(string|int $id, array{email?: string, name?: string, company?: string} $traits = [])
 * @method static void track(string $event, array<array-key, mixed> $properties = [])
 * @method static void metric(string $name, int|float $value, array<string, string|int|float|bool> $labels = [], string|null $type = null, string|null $unit = null)
 * @method static bool flag(string $name, bool $fallback)
 * @method static string variant(string $name, string $fallback)
 * @method static mixed withUser(string|int|null $id, callable $fn)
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

        // @phpstan-ignore argument.templateType (the name is dynamic: the `T` of withUser only exists at the call site)
        return $client->{$name}(...$arguments);
    }

    /** The calls that exist here: the other ones on `Client` belong to the integrations. */
    private const CALLS = [
        'init', 'debug', 'info', 'warn', 'error', 'captureError', 'identify', 'track', 'metric', 'flag',
        'variant', 'withUser', 'ready', 'flush', 'close',
    ];
}
