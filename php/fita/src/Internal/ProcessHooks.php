<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * What the SDK listens to in the process: PHP warnings, the unhandled error, the fatal error, the end of the
 * process and `SIGTERM`.
 *
 * The rule for all of them: the process ends the way it would without the SDK, with the same output and the same
 * code. The handler the app already had keeps receiving everything, and that handler decides.
 *
 * @internal
 */
final class ProcessHooks
{
    /** How much extra memory the SDK asks for to send the error of whoever ran out of it. */
    private const EXTRA_MEMORY = 5 * 1024 * 1024;

    /** @var list<\Closure(): void> what undoes each hook, in the order they were added */
    private array $undo = [];

    private bool $removed = false;

    /** The unhandled error already went through the handler: the fatal that PHP raises next is the same one. */
    private bool $uncaughtSeen = false;

    /**
     * Reserved memory, released at the end: an out-of-memory error also needs a little of it to be sent.
     *
     * @phpstan-ignore property.onlyWritten (nobody reads it: what matters is the space it takes up)
     */
    private ?string $memoryReserve = null;

    public function __construct(private readonly Guard $guard)
    {
    }

    /**
     * Turns on what the configuration asks for.
     *
     * @param 'web'|'cli' $mode
     */
    public function install(Settings $settings, string $mode, Recorder $recorder, Flusher $flusher): void
    {
        if ($settings->phpErrors) {
            $this->hookPhpErrors($recorder);
        }
        if ($settings->captureUncaught) {
            $this->hookUncaught($recorder);
            // a fatal error (memory, time, syntax) goes through no handler: only at the end of the process
            $this->memoryReserve = str_repeat('x', 32768);
        }
        if ($settings->flushOnExit) {
            $this->hookShutdown($flusher, $recorder, $settings->captureUncaught);
            if ($mode === 'cli') {
                $this->hookSigterm($flusher, $recorder);
            }
        }
    }

    /**
     * Removes the hooks, from last to first. One that sits under someone else's handler cannot be removed: it stays,
     * and just passes things along.
     */
    public function remove(): void
    {
        $this->removed = true;
        foreach (array_reverse($this->undo) as $undo) {
            try {
                $undo();
            } catch (\Throwable) {
                // a hook that does not come off does not keep the others from coming off
            }
        }
        $this->undo = [];
        $this->memoryReserve = null;
    }

    private function hookPhpErrors(Recorder $recorder): void
    {
        /** @var callable|null $previous the handler the app already had */
        $previous = null;
        $handler = function (int $errno, string $errstr, string $errfile = '', int $errline = 0) use ($recorder, &$previous): bool {
            $silenced = (error_reporting() & $errno) === 0;
            if ($silenced && $this->guard->inside()) {
                // a warning silenced with @ inside the SDK itself (a cache file that does not exist) belongs to
                // the SDK, and does not reach the app's handler
                return true;
            }
            if (!$silenced && !$this->removed) {
                $this->guard->run('php', null, static fn () => $recorder->line(
                    self::levelOf($errno),
                    $errstr,
                    ['file' => $errfile, 'line' => $errline, 'php_error' => self::errorName($errno)],
                    'php',
                ));
            }

            // PHP (or the earlier handler) goes on handling the error as it would without the SDK
            return $previous !== null && (bool) $previous($errno, $errstr, $errfile, $errline);
        };
        $previous = set_error_handler($handler);
        $this->undo[] = static function () use ($handler): void {
            $current = set_error_handler(static fn (): bool => false);
            restore_error_handler();
            if ($current === $handler) {
                restore_error_handler();
            }
        };
    }

    private static function levelOf(int $errno): string
    {
        return match ($errno) {
            E_USER_ERROR, E_RECOVERABLE_ERROR => 'error',
            E_WARNING, E_USER_WARNING, E_CORE_WARNING, E_COMPILE_WARNING => 'warn',
            E_DEPRECATED, E_USER_DEPRECATED => 'debug',
            default => 'info',
        };
    }

    private static function errorName(int $errno): string
    {
        return match ($errno) {
            E_WARNING => 'E_WARNING',
            E_NOTICE => 'E_NOTICE',
            E_USER_ERROR => 'E_USER_ERROR',
            E_USER_WARNING => 'E_USER_WARNING',
            E_USER_NOTICE => 'E_USER_NOTICE',
            E_RECOVERABLE_ERROR => 'E_RECOVERABLE_ERROR',
            E_DEPRECATED => 'E_DEPRECATED',
            E_USER_DEPRECATED => 'E_USER_DEPRECATED',
            E_CORE_WARNING => 'E_CORE_WARNING',
            E_COMPILE_WARNING => 'E_COMPILE_WARNING',
            default => 'E_' . $errno,
        };
    }

    private function hookUncaught(Recorder $recorder): void
    {
        /** @var callable|null $previous the handler the app already had */
        $previous = null;
        $handler = function (\Throwable $error) use ($recorder, &$previous): void {
            $this->uncaughtSeen = true;
            if (!$this->removed) {
                $this->guard->run('uncaught', null, static fn () => $recorder->capture($error, [], false, 'set_exception_handler'));
            }
            if ($previous !== null) {
                // the app's handler decides, as it would without the SDK
                $previous($error);

                return;
            }
            // With no handler from the app, the error goes back to PHP, which writes it and exits (255 on the
            // command line) as it would without the SDK. The send goes out at the end of the process, with a
            // 2 s timeout.
            set_exception_handler(null);

            throw $error;
        };
        $previous = set_exception_handler($handler);
        $this->undo[] = static function () use ($handler, $previous): void {
            $current = set_exception_handler(null);
            set_exception_handler($current === $handler ? $previous : $current);
        };
    }

    /** @param bool $fatal does the app want the fatal error sent? */
    private function hookShutdown(Flusher $flusher, Recorder $recorder, bool $fatal): void
    {
        $end = function () use ($flusher, $recorder, $fatal): void {
            if ($this->removed) {
                return;
            }
            $this->memoryReserve = null;
            $flusher->atShutdown(function () use ($recorder, $fatal): void {
                if ($fatal) {
                    $this->captureFatal($recorder);
                }
                $recorder->sayBurst();
            });
        };
        // A shutdown function registered from inside another goes to the end of the line: that way the send runs
        // after the shutdown functions the app registered, and `fastcgi_finish_request` does not cut off the
        // output of any of them.
        register_shutdown_function(static function () use ($end): void {
            register_shutdown_function($end);
        });
    }

    /**
     * `SIGTERM` kills the process without running the shutdown functions. If the app has no handler of its own (and
     * with the `pcntl` and `posix` extensions), the SDK catches the signal, waits up to 2 s for data to be sent and
     * raises the signal again with the default action, so that the process ends the way it would without the SDK.
     * With a handler from the app, that handler decides.
     */
    private function hookSigterm(Flusher $flusher, Recorder $recorder): void
    {
        if (!function_exists('pcntl_signal') || !function_exists('pcntl_signal_get_handler')
            || !function_exists('pcntl_async_signals') || !function_exists('posix_kill') || !defined('SIGTERM')) {
            return;
        }
        try {
            if (pcntl_signal_get_handler(SIGTERM) !== SIG_DFL) {
                return;
            }
            $async = pcntl_async_signals(true);
            $handler = fn () => $this->guard->soon(static fn () => self::onTerm($flusher, $recorder));
            pcntl_signal(SIGTERM, $handler);
            $this->undo[] = static function () use ($handler, $async): void {
                if (pcntl_signal_get_handler(SIGTERM) === $handler) {
                    pcntl_signal(SIGTERM, SIG_DFL);
                    pcntl_async_signals($async);
                }
            };
        } catch (\Throwable) {
            // without the hook, the signal ends the process as it would without the SDK
        }
    }

    private static function onTerm(Flusher $flusher, Recorder $recorder): void
    {
        try {
            pcntl_signal(SIGTERM, SIG_DFL);
            $recorder->sayBurst();
            $flusher->atSignal();
        } catch (\Throwable) {
            // the process dies from the signal anyway
        }
        posix_kill((int) getmypid(), SIGTERM);
    }

    /** Sends the error that took PHP down, if it was one. */
    private function captureFatal(Recorder $recorder): void
    {
        $last = error_get_last();
        $fatal = E_ERROR | E_PARSE | E_CORE_ERROR | E_COMPILE_ERROR;
        if ($last === null || ($last['type'] & $fatal) === 0) {
            return;
        }
        if ($this->uncaughtSeen && str_starts_with($last['message'], 'Uncaught ')) {
            // it is the error the handler already sent, handed back to PHP
            return;
        }
        if (str_starts_with($last['message'], 'Allowed memory size')) {
            $limit = self::bytes((string) ini_get('memory_limit'));
            if ($limit > 0) {
                @ini_set('memory_limit', (string) ($limit + self::EXTRA_MEMORY));
            }
        }
        $recorder->capture(null, [], false, 'fatal_error', [[
            'type' => $last['type'] === E_PARSE ? 'ParseError' : 'FatalError',
            'value' => $last['message'],
            'stacktrace' => ['frames' => [Errors::frame($last['file'], $last['line'], '{main}')]],
        ]]);
    }

    /** A size written as in php.ini (`128M`), in bytes; -1 for no limit. */
    private static function bytes(string $value): int
    {
        $value = trim($value);
        if ($value === '' || $value === '-1') {
            return -1;
        }
        $n = (int) $value;

        return match (strtolower(substr($value, -1))) {
            'g' => $n * 1024 ** 3,
            'm' => $n * 1024 ** 2,
            'k' => $n * 1024,
            default => $n,
        };
    }
}
