<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * An in-memory send queue: logs, errors, events, traces and metrics, each with its own.
 *
 * PHP has no background thread, so the queue does not send by itself: the client does, at the moments when it
 * can (`Flusher`: at the end of the request, after delivering the response; in a `flush`; and, in a
 * long-running command-line process, on the first call after the batch became ready). Only the accounting
 * lives here: what is in the queue, when a batch is ready (1 s, 500 items or 1 MB, whichever comes first), the
 * backoff after a failure (1 s, 2 s, 4 s… up to 5 min, or the `Retry-After`) and the cap, which throws away the
 * lowest priority first (`debug`, then `info`), and errors last.
 *
 * @internal
 *
 * @phpstan-import-type Batch from Settings
 */
final class Lane
{
    public const MAX_BACKOFF = 300.0;

    /**
     * How many errors go at once, each in a request of its own: Fita answers one only after storing it, and one by one
     * a burst would still be here when the process ends (`contract/sending.json`).
     */
    public const ERRORS_AT_ONCE = 20;

    /** @var list<array{0: string, 1: int}> the item, already in JSON, and the priority (0 debug … 3 error) */
    private array $items = [];
    private int $bytes = 0;
    private ?float $firstAt = null;
    private float $backoff = 0.0;
    private float $wakeAt = 0.0;

    /** When this queue last sent. */
    private float $sentAt = 0.0;

    /**
     * @param bool $together the items of a burst go at the same time, each in its request (`ERRORS_AT_ONCE`)
     * @param \Closure(list<string>): string $wrap joins the items of a batch into the request body
     */
    public function __construct(
        private readonly int $maxItems,
        private readonly int $maxBytes,
        private readonly int $maxBuffer,
        private readonly float $interval,
        private readonly \Closure $wrap,
        public readonly bool $together = false,
    ) {
    }

    /**
     * The client's queues, by name. The logs one gets the whole cap, and each of the others a quarter of it.
     *
     * @param Batch $batch
     * @return array<string, Lane>
     */
    public static function all(int $buffer, array $batch): array
    {
        $list = static fn (array $items): string => '[' . implode(',', $items) . ']';
        ['interval' => $interval, 'max_items' => $items, 'max_bytes' => $bytes] = $batch;
        $quarter = intdiv($buffer, 4);

        return [
            'logs' => new self($items, $bytes, $buffer, $interval, $list),
            // an error goes out alone and right away: it is the one that matters most to deliver
            'errors' => new self(1, 1024 * 1024, $quarter, $interval, static fn (array $items): string => $items[0] ?? '', true),
            'events' => new self($items, $bytes, $quarter, $interval, $list),
            'traces' => new self(min(100, $items), $bytes, $quarter, $interval, static fn (array $items): string => '{"resourceSpans":' . $list($items) . '}'),
            'metrics' => new self(min(20, $items), $bytes, $quarter, $interval, static fn (array $items): string => '{"resourceMetrics":' . $list($items) . '}'),
        ];
    }

    /** The backoff after one more failure: 1 s, 2 s, 4 s… up to 5 min. */
    public static function nextBackoff(float $last): float
    {
        return min(self::MAX_BACKOFF, $last > 0 ? $last * 2 : 1.0);
    }

    /** How many items are waiting. */
    public function size(): int
    {
        return count($this->items);
    }

    /** One more item. Returns how many items the cap threw away. */
    public function push(string $data, int $priority, float $now): int
    {
        $this->items[] = [$data, $priority];
        $this->bytes += strlen($data);
        $this->firstAt ??= $now;

        return $this->bytes > $this->maxBuffer ? $this->shed() : 0;
    }

    /** Is the batch ready to go (and is the backoff after a failure over)? */
    public function due(float $now): bool
    {
        if ($this->items === [] || $now < $this->wakeAt) {
            return false;
        }
        if ($this->together) {
            // the first error goes right away, and the ones right behind it wait to go together: one by one, a burst
            // would hold the command for as long as Fita takes to answer each
            return count($this->items) >= self::ERRORS_AT_ONCE || $now - $this->sentAt >= $this->interval;
        }

        return count($this->items) >= $this->maxItems
            || $this->bytes >= $this->maxBytes
            || $now - ($this->firstAt ?? $now) >= $this->interval;
    }

    /** Another process saw Fita down: this queue waits until then too. */
    public function holdUntil(float $at): void
    {
        $this->wakeAt = max($this->wakeAt, $at);
    }

    /** When the backoff after a failure ends (0 without one). */
    public function wakeAt(): float
    {
        return $this->wakeAt;
    }

    /**
     * The next batches, up to `$most`: the body of each request and how many items it carries.
     *
     * @return list<array{0: string, 1: int}>
     */
    public function take(int $most): array
    {
        $next = array_column(array_slice($this->items, 0, $this->maxItems * $most), 0);
        $batches = [];
        while ($next !== [] && count($batches) < $most) {
            [$body, $batch] = $this->batch($next);
            $batches[] = [$body, count($batch)];
        }

        return $batches;
    }

    /**
     * The `$count` items from `$from` on went out (or were rejected, and do not come back): removes them from the queue.
     */
    public function remove(int $from, int $count): void
    {
        foreach (array_splice($this->items, $from, $count) as [$data]) {
            $this->bytes -= strlen($data);
        }
    }

    /** Fita answered everything that was sent. */
    public function settled(float $now): void
    {
        $this->backoff = 0.0;
        $this->wakeAt = 0.0;
        $this->sentAt = $now;
        // the rest goes out right away, without waiting for the interval
        $this->firstAt = $this->items === [] ? null : $now - $this->interval;
    }

    /** The batch did not go out and should be tried again: wait 1 s, 2 s, 4 s… or the `Retry-After`. */
    public function failed(?float $retryAfter, float $now): void
    {
        $this->backoff = self::nextBackoff($this->backoff);
        $this->wakeAt = $now + ($retryAfter ?? $this->backoff);
    }

    /**
     * Everything in the queue, leaving the queue empty (to store on disk).
     *
     * @return list<string>
     */
    public function drainItems(): array
    {
        $out = array_column($this->items, 0);
        $this->items = [];
        $this->bytes = 0;
        $this->firstAt = null;

        return $out;
    }

    /**
     * The next batch from a list of items, in this queue's size: the request body and its items, which are
     * removed from the list.
     *
     * @param list<string> $items
     * @return array{0: string, 1: list<string>}
     */
    public function batch(array &$items): array
    {
        $count = 0;
        $size = 0;
        foreach ($items as $item) {
            $size += strlen($item);
            if ($count >= $this->maxItems || ($count > 0 && $size > $this->maxBytes)) {
                break;
            }
            $count++;
        }
        $batch = array_splice($items, 0, $count);

        return [($this->wrap)($batch), $batch];
    }

    /** Full: the lowest priority goes first, from oldest to newest, until it is at 90% of the cap. */
    private function shed(): int
    {
        $target = $this->maxBuffer * 0.9;
        $dropped = 0;
        for ($priority = 0; $priority < 4 && $this->bytes > $target; $priority++) {
            $keep = [];
            foreach ($this->items as $item) {
                if ($this->bytes > $target && $item[1] === $priority) {
                    $this->bytes -= strlen($item[0]);
                    $dropped++;
                } else {
                    $keep[] = $item;
                }
            }
            $this->items = $keep;
        }
        if ($this->items === []) {
            $this->firstAt = null;
        }

        return $dropped;
    }
}
