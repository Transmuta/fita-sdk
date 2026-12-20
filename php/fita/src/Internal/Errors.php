<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * An error in Sentry's format, which Fita's ingest reads (`POST /api/<n>/envelope/`).
 *
 * Using their protocol, and not one of our own, is what lets the same server accept Sentry's SDKs and
 * Fita's without two entry points.
 *
 * The stack goes from the oldest frame to the newest, and the last one is where it broke. The chain of causes
 * (`getPrevious()`) goes from the deepest cause to the error the app saw, which comes last. No function
 * arguments and no source code: only file, line and function. PHP's `getTrace()` can hold the arguments
 * (with `zend.exception_ignore_args` off), so only the `file`, `line`, `class`, `type` and `function` keys
 * are read, and `getTraceAsString()` is never used.
 *
 * @internal
 */
final class Errors
{
    public const MAX_FRAMES = 50;
    public const MAX_CAUSES = 5;

    /**
     * The stack frames, from oldest to newest, with at most the 50 closest to the error.
     *
     * In each frame, `getTrace()` gives the line of the call and the function called. A Sentry frame wants the
     * function the line is in: that is the one in the next frame (the caller).
     *
     * @return list<array<string, mixed>>
     */
    public static function frames(\Throwable $error): array
    {
        $trace = $error->getTrace();
        $out = [];
        $file = $error->getFile();
        $line = $error->getLine();
        $count = count($trace);
        for ($i = 0; $i <= $count; $i++) {
            $caller = $trace[$i] ?? null;
            $function = $caller !== null ? self::functionName($caller) : '{main}';
            if ($file !== '' && $file !== null) {
                $out[] = self::frame($file, $line, $function);
            }
            if ($caller === null) {
                break;
            }
            $file = isset($caller['file']) && is_string($caller['file']) ? $caller['file'] : null;
            $line = isset($caller['line']) && is_int($caller['line']) ? $caller['line'] : 0;
            if (count($out) >= self::MAX_FRAMES) {
                break;
            }
        }

        return array_reverse($out);
    }

    /** @param array<string, mixed> $call */
    private static function functionName(array $call): string
    {
        $function = is_string($call['function'] ?? null) ? $call['function'] : '';
        $class = is_string($call['class'] ?? null) ? $call['class'] : '';
        $type = is_string($call['type'] ?? null) ? $call['type'] : '::';

        return $class !== '' ? $class . $type . $function : $function;
    }

    /**
     * A stack frame, in Sentry's format.
     *
     * @return array<string, mixed>
     */
    public static function frame(string $file, int $line, string $function): array
    {
        return [
            'filename' => $file,
            'abs_path' => $file,
            'function' => $function,
            'lineno' => $line,
            'in_app' => self::inApp($file),
        ];
    }

    /** Does the file belong to the app, and not to a dependency? */
    private static function inApp(string $path): bool
    {
        $normalized = str_replace('\\', '/', $path);

        return !str_contains($normalized, '/vendor/') && !str_starts_with($normalized, 'phar://');
    }

    /** The stack as text, the way PHP writes it, but without the function arguments. */
    public static function stackText(\Throwable $error): string
    {
        $lines = [get_class($error) . ': ' . $error->getMessage() . ' in ' . $error->getFile() . ':' . $error->getLine()];
        $i = 0;
        foreach ($error->getTrace() as $call) {
            if ($i >= self::MAX_FRAMES) {
                break;
            }
            $where = isset($call['file']) && is_string($call['file'])
                ? $call['file'] . '(' . (is_int($call['line'] ?? null) ? $call['line'] : 0) . ')'
                : '[internal function]';
            $lines[] = '#' . $i . ' ' . $where . ': ' . self::functionName($call) . '()';
            $i++;
        }
        $lines[] = '#' . $i . ' {main}';

        return implode("\n", $lines);
    }

    /**
     * One error of the chain, with its stack.
     *
     * @return array<string, mixed>
     */
    private static function one(mixed $error): array
    {
        if ($error instanceof \Throwable) {
            $value = ['type' => self::shortName(get_class($error)), 'value' => $error->getMessage()];
            $class = get_class($error);
            $slash = strrpos($class, '\\');
            if ($slash !== false) {
                $value['module'] = substr($class, 0, $slash);
            }
            $frames = self::frames($error);
            if ($frames !== []) {
                $value['stacktrace'] = ['frames' => $frames];
            }

            return $value;
        }
        // `captureError('text')` and the like: no stack, with the value as the message
        if (is_string($error)) {
            $message = $error;
        } elseif ($error instanceof \Stringable) {
            try {
                $message = (string) $error;
            } catch (\Throwable) {
                $message = '<' . get_class($error) . '>';
            }
        } else {
            $json = json_encode($error, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES | JSON_PARTIAL_OUTPUT_ON_ERROR);
            $message = is_string($json) ? $json : get_debug_type($error);
        }

        return ['type' => 'Error', 'value' => $message];
    }

    private static function shortName(string $class): string
    {
        $slash = strrpos($class, '\\');

        return $slash === false ? $class : substr($class, $slash + 1);
    }

    /**
     * The chain of the error, from the deepest cause up to it, in Sentry's `exception.values` format.
     *
     * @return list<array<string, mixed>>
     */
    public static function exceptionValues(mixed $error): array
    {
        $chain = [];
        $seen = [];
        $current = $error;
        while ($current !== null && count($chain) < self::MAX_CAUSES) {
            if (is_object($current)) {
                $id = spl_object_id($current);
                if (isset($seen[$id])) {
                    break;
                }
                $seen[$id] = true;
            }
            $chain[] = self::one($current);
            $current = $current instanceof \Throwable ? $current->getPrevious() : null;
        }

        return array_reverse($chain);
    }

    /**
     * The fields of a PSR-3 log: the error that comes in `exception`, as the standard asks, goes in `error`,
     * which is where Fita reads it.
     *
     * @param array<array-key, mixed> $context
     * @return array<array-key, mixed>
     */
    public static function fromContext(array $context): array
    {
        if (($context['exception'] ?? null) instanceof \Throwable) {
            $context['error'] = $context['exception'];
            unset($context['exception']);
        }

        return $context;
    }

    /** An event id: 32 hexadecimal characters, as Sentry requires. */
    public static function eventId(): string
    {
        return bin2hex(random_bytes(16));
    }

    /**
     * Compact JSON, like `JSON.stringify`: no spaces, accents and emoji in UTF-8, and invalid UTF-8 replaced
     * (the server would reject it).
     */
    public static function json(mixed $value): string
    {
        $out = json_encode(
            $value,
            JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES | JSON_INVALID_UTF8_SUBSTITUTE | JSON_PARTIAL_OUTPUT_ON_ERROR,
            512,
        );

        return is_string($out) ? $out : 'null';
    }

    /**
     * The Sentry envelope with one event: header, item header and the event, one per line. `length` is the
     * number of bytes of the event in UTF-8.
     *
     * @param array<string, string> $sdk
     */
    public static function envelope(mixed $event, string $eventId, array $sdk, ?float $now = null): string
    {
        $body = self::json($event);
        $header = self::json(['event_id' => $eventId, 'sent_at' => Clock::iso($now ?? microtime(true)), 'sdk' => $sdk]);
        $item = self::json(['type' => 'event', 'length' => strlen($body)]);

        return $header . "\n" . $item . "\n" . $body . "\n";
    }
}
