<?php

declare(strict_types=1);

namespace FitaSh\Tests\Support;

/** Laravel's `QueryException`, as far as the SDK looks at it: the query apart, and written with its values in the message. */
final class QueryError extends \PDOException
{
    public function __construct(\PDOException $cause, private readonly string $sql, string $message)
    {
        parent::__construct('', 0, $cause);
        $this->message = $message;
        $this->code = $cause->getCode();
        $this->errorInfo = $cause->errorInfo;
    }

    public function getSql(): string
    {
        return $this->sql;
    }
}
