<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The breadcrumb trail (`contract/breadcrumbs.json`): the request's last steps, which go with its error. One per
 * request, never one per process, which would put one user's steps on another user's error.
 *
 * @internal
 *
 * @phpstan-type Crumb array{timestamp: float, category: string, type?: string, level?: string, message?: string, data?: array<string, mixed>}
 */
final class Trail
{
    public const MAX = 50;
    public const MAX_TEXT = 300;

    /** Each log level in Sentry's words. */
    public const LEVELS = ['debug' => 'debug', 'info' => 'info', 'warn' => 'warning', 'error' => 'error'];

    /** @var list<Crumb> */
    private array $crumbs = [];

    /**
     * A log. What a driver wrote in it is hidden first: in one line and cut, a password would lose the `@` that ends it,
     * and Postgres's lines the break that starts them, and the redaction before sending would let them through.
     * `$logger` says when it is an ORM's query.
     */
    public function log(float $now, string $level, string $message, Redact $policy, ?string $logger = null): void
    {
        $isQuery = QueryLog::isLogger($logger);
        $message = $policy->around(Redact::cut(ClosureFile::hide($message)), static fn (string $text): string => DriverText::hide($text, query: $isQuery));
        $this->add(['timestamp' => $now, 'category' => 'log', 'level' => self::LEVELS[$level], 'message' => self::short($message)]);
    }

    /** A request the app made. `$url` is already clean (`Address`). */
    public function http(float $now, string $method, string $url, ?int $status): void
    {
        $data = ['method' => $method, 'url' => $url] + ($status !== null ? ['status_code' => $status] : []);
        $this->add(['timestamp' => $now, 'category' => 'http', 'type' => 'http', 'data' => $data]);
    }

    /** @param Crumb $crumb */
    private function add(array $crumb): void
    {
        $this->crumbs[] = $crumb;
        if (count($this->crumbs) > self::MAX) {
            array_shift($this->crumbs);
        }
    }

    /** @return list<Crumb> */
    public function values(): array
    {
        return $this->crumbs;
    }

    /**
     * The text without line breaks or extra spaces, up to the limit. Unicode's stay: a plain one ends a value for the
     * redaction, which comes later.
     */
    private static function short(string $text): string
    {
        // no more than what can show up in the result: the message may have megabytes
        $clean = trim((string) preg_replace('/[ \t\r\n]++/', ' ', substr($text, 0, self::MAX_TEXT * 8)));
        $cut = Text::cut($clean, self::MAX_TEXT);

        return $cut === $clean ? $clean : Text::cut($clean, self::MAX_TEXT - 1) . '…';
    }
}
