<?php

declare(strict_types=1);

namespace FitaSh\Monolog;

use FitaSh\Client;
use FitaSh\Fita;
use FitaSh\Internal\Errors;
use Monolog\Handler\AbstractProcessingHandler;
use Monolog\Level;
use Monolog\LogRecord;

/**
 * The Monolog handler that sends to Fita, for every app that already writes through Monolog: Laravel
 * (which adds it to the stack automatically), Symfony (the bundle adds it to the `monolog` config), Slim
 * and anything else. Outside a framework, it takes one line:
 *
 * ```php
 * $logger->pushHandler(new \FitaSh\Monolog\Handler());
 * ```
 *
 * The package does not depend on Monolog: this class is only loaded by apps that use it, and those already
 * have Monolog 3. The Monolog level becomes Fita's (`emergency`, `alert` and `critical` are `error`;
 * `notice` is `info`), the context's `exception` becomes the `error` field (name, message and stack, without
 * arguments), the processors' `extra` goes into the fields, and the channel goes in `logger`. The minimum
 * level is the `log_level` from `Fita::init`: the handler's own stays at `debug`, unless the app says
 * otherwise.
 *
 * A message built by a processor (`PsrLogMessageProcessor` replaces `{password}` with the raw value) gets
 * here already built: the SDK removes from it the values of fields with a secret name, which become
 * `[redacted]`, like the field itself.
 */
class Handler extends AbstractProcessingHandler
{
    private ?Client $client = null;

    public function __construct(int|string|Level $level = Level::Debug, bool $bubble = true)
    {
        parent::__construct($level, $bubble);
    }

    /**
     * Another client in place of the one from `Fita` (for tests).
     *
     * @internal
     */
    public function useClient(Client $client): static
    {
        $this->client = $client;

        return $this;
    }

    protected function write(LogRecord $record): void
    {
        try {
            $level = match ($record->level) {
                Level::Emergency, Level::Alert, Level::Critical, Level::Error => 'error',
                Level::Warning => 'warn',
                Level::Debug => 'debug',
                default => 'info',
            };
            $fields = Errors::fromContext($record->context);
            foreach ($record->extra as $k => $v) {
                $fields[$k] ??= $v;
            }
            ($this->client ?? Fita::client())->logAs($level, $record->message, $fields, $record->channel);
        } catch (\Throwable) {
            // never takes the app down
        }
    }
}
