<?php

declare(strict_types=1);

namespace FitaSh;

use FitaSh\Internal\Errors;
use FitaSh\Internal\Text;

/**
 * The methods of `Psr3Logger` (see there).
 *
 * @internal
 */
trait Psr3LoggerMethods
{
    public function __construct(private readonly ?string $channel = null, private readonly ?Client $client = null)
    {
    }

    /**
     * @param string|\Stringable $message
     * @param array<array-key, mixed> $context
     */
    public function emergency($message, array $context = []): void
    {
        $this->log('emergency', $message, $context);
    }

    /**
     * @param string|\Stringable $message
     * @param array<array-key, mixed> $context
     */
    public function alert($message, array $context = []): void
    {
        $this->log('alert', $message, $context);
    }

    /**
     * @param string|\Stringable $message
     * @param array<array-key, mixed> $context
     */
    public function critical($message, array $context = []): void
    {
        $this->log('critical', $message, $context);
    }

    /**
     * @param string|\Stringable $message
     * @param array<array-key, mixed> $context
     */
    public function error($message, array $context = []): void
    {
        $this->log('error', $message, $context);
    }

    /**
     * @param string|\Stringable $message
     * @param array<array-key, mixed> $context
     */
    public function warning($message, array $context = []): void
    {
        $this->log('warning', $message, $context);
    }

    /**
     * @param string|\Stringable $message
     * @param array<array-key, mixed> $context
     */
    public function notice($message, array $context = []): void
    {
        $this->log('notice', $message, $context);
    }

    /**
     * @param string|\Stringable $message
     * @param array<array-key, mixed> $context
     */
    public function info($message, array $context = []): void
    {
        $this->log('info', $message, $context);
    }

    /**
     * @param string|\Stringable $message
     * @param array<array-key, mixed> $context
     */
    public function debug($message, array $context = []): void
    {
        $this->log('debug', $message, $context);
    }

    /**
     * The PSR-3 level becomes Fita's (`emergency`, `alert` and `critical` are `error`; `notice` is `info`),
     * and the `{names}` in the message are replaced by the fields, as PSR-3 requires; the `{name}` of a field
     * that must not leave the app (`{password}`, `{token}`) becomes `[redacted]`, like the field.
     *
     * @param mixed $level
     * @param string|\Stringable $message
     * @param array<array-key, mixed> $context
     */
    public function log($level, $message, array $context = []): void
    {
        try {
            $name = is_string($level) || $level instanceof \Stringable ? strtolower((string) $level) : 'info';
            $mapped = match ($name) {
                'emergency', 'alert', 'critical', 'error' => 'error',
                'warning', 'warn' => 'warn',
                'debug' => 'debug',
                default => 'info',
            };
            $client = $this->client ?? Fita::client();
            $text = is_scalar($message) || $message instanceof \Stringable ? (string) $message : '';
            if (str_contains($text, '{')) {
                $text = (string) preg_replace_callback('/\{([A-Za-z0-9_.]+)\}/', static function (array $m) use ($context, $client): string {
                    if (!array_key_exists($m[1], $context)) {
                        return $m[0];
                    }
                    if ($client->secretField($m[1])) {
                        // the field is sent redacted, and so is the part of the message that comes from it
                        return '[redacted]';
                    }
                    $value = $context[$m[1]];
                    if (is_scalar($value) || $value instanceof \Stringable) {
                        return Text::of($value);
                    }

                    return $m[0];
                }, $text);
            }
            $client->logAs($mapped, $text, Errors::fromContext($context), $this->channel);
        } catch (\Throwable) {
            // never takes the app down
        }
    }
}
