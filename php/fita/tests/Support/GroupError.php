<?php

declare(strict_types=1);

namespace FitaSh\Tests\Support;

/** Several errors in one, as Symfony Messenger's `HandlerFailedException` gives them. */
final class GroupError extends \RuntimeException
{
    /** @param list<\Throwable> $inside */
    public function __construct(string $message, private readonly array $inside)
    {
        parent::__construct($message, 0, $inside[0] ?? null);
    }

    /** @return list<\Throwable> */
    public function getWrappedExceptions(): array
    {
        return $this->inside;
    }
}
