<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * Sending what is on disk (`Spool`), from this process and from the others.
 *
 * One process at a time on the whole machine, with the send lock: whoever has it sends for everyone, and the
 * others carry on without waiting for Fita.
 *
 * @internal
 *
 * @phpstan-type Pending array{files: list<string>, items: list<string>, size: int, count: int}
 */
final class Shipper
{
    /** How many requests go out in parallel in a round. */
    private const TOGETHER = 8;

    public function __construct(private readonly Spool $spool, private readonly Clock $clock)
    {
    }

    /**
     * Sends what is on disk up to the deadline. One request at a time: if another is already sending, it takes this
     * one's data too, and nobody waits here. With `$wait` (the command line, which does not hold the site), waits for
     * the time of the next attempt, if it fits before the deadline.
     *
     * @param Delivery $shape the size and shape of each queue's batch
     */
    public function ship(Api $api, Delivery $shape, float $deadline, bool $wait): void
    {
        while (($now = $this->clock->now()) < $deadline - Delivery::MARGIN) {
            $this->spool->refresh();
            if (!$this->spool->waiting($this->spool->open($now))) {
                $wake = $wait ? $this->spool->wake() : null;
                if ($wake === null || $wake >= $deadline - 2 * Delivery::MARGIN) {
                    return;
                }
                $this->clock->sleep(max(0.01, $wake - $now));
                continue;
            }
            if (!$this->spool->lock()) {
                if (!$wait) {
                    return;
                }
                // a page is sending: the command waits for it to finish
                $this->clock->sleep(0.05);
                continue;
            }
            try {
                $moved = $this->shipLocked($api, $shape, $deadline);
            } finally {
                $this->spool->unlock();
            }
            if (!$moved) {
                return;
            }
            // once more: whoever arrived while the lock was held here wrote theirs and left
        }
    }

    /** @return bool whether any file moved */
    private function shipLocked(Api $api, Delivery $shape, float $deadline): bool
    {
        $moved = false;
        while ($this->clock->now() < $deadline - Delivery::MARGIN) {
            // errors first (the order is that of the file name), and each queue from oldest to newest
            // `count` is how many items came from the files, to know afterwards whether any went out
            $queue = array_map(
                static fn (array $q): array => $q + ['count' => count($q['items'])],
                $this->spool->take($this->spool->open($this->clock->now())),
            );
            if ($queue === []) {
                break;
            }
            $moved = true;
            try {
                while ($queue !== [] && ($now = $this->clock->now()) < $deadline - Delivery::MARGIN) {
                    $this->round($api, $shape, $queue, $deadline - $now);
                }
            } finally {
                // the time is up: what is left goes back, without changing the backoff
                foreach ($queue as $q) {
                    $this->putBack($q);
                }
            }
        }

        return $moved;
    }

    /**
     * A round of requests. A queue that was emptied deletes its files, and one that failed puts them back: both leave
     * `$queue`.
     *
     * @param array<string, Pending> $queue
     */
    private function round(Api $api, Delivery $shape, array &$queue, float $left): void
    {
        $jobs = self::jobs($shape, $queue, $api->parallel());
        $verdicts = $api->post($jobs, $left, $this->spool->failing());
        $now = $this->clock->now();
        $down = Api::nobodyAnswered($verdicts);
        if ($down) {
            $this->spool->failed(null, null, $now);
        }
        /** @var array<string, list<string>> $back what did not go out from each queue, in the order it was in */
        $back = [];
        foreach ($verdicts as $i => $verdict) {
            ['lane' => $name, 'items' => $items] = $jobs[$i];
            if ($verdict['retry']) {
                if (!$down && !isset($back[$name])) {
                    $this->spool->failed($name, $verdict['after'], $now);
                }
                $back[$name] = [...$back[$name] ?? [], ...$items];
                continue;
            }
            if (!isset($back[$name])) {
                $this->spool->succeeded($name);
            }
            if (!$verdict['ok']) {
                $api->refused($name, $verdict['status'], $verdict['code']);
            }
        }
        foreach ($queue as $name => $q) {
            $q['items'] = [...$back[$name] ?? [], ...$q['items']];
            if ($q['items'] === []) {
                $this->spool->done($q['files']);
                unset($queue[$name]);
            } elseif ($down || isset($back[$name])) {
                $this->putBack($q);
                unset($queue[$name]);
            }
        }
    }

    /**
     * The batches of a round, which are removed from `$queue`: one from each queue, and the slots left over for
     * errors, which go one per request.
     *
     * @param array<string, Pending> $queue
     * @return list<array{lane: string, body: string, items: list<string>}>
     */
    private static function jobs(Delivery $shape, array &$queue, bool $together): array
    {
        $jobs = [];
        foreach (array_keys($queue) as $name) {
            $room = $name === 'errors' ? self::TOGETHER - count($queue) + 1 : 1;
            if (!$together) {
                // one after another: with Fita silent, one timeout, not the sum of them all
                $room = $jobs === [] ? 1 : 0;
            }
            for ($i = 0; $i < $room && $queue[$name]['items'] !== []; $i++) {
                [$body, $items] = $shape->batch($name, $queue[$name]['items']);
                $jobs[] = ['lane' => $name, 'body' => $body, 'items' => $items];
            }
        }

        return $jobs;
    }

    /** @param Pending $q */
    private function putBack(array $q): void
    {
        $this->spool->putBack($q['files'], $q['items'], count($q['items']) === $q['count']);
    }
}
