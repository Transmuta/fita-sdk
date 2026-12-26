<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * This process's in-memory queues, and sending them directly.
 *
 * This is the path for the command line, and for the web when the SDK's directory is not there. With the
 * directory, on the web, what is here goes to disk (`park`), and `Shipper` does the sending.
 *
 * @internal
 *
 * @phpstan-import-type Verdict from Api
 * @phpstan-type Job array{lane: string, body: string, count: int}
 */
final class Delivery
{
    /** With less than this left before the deadline, it is not worth starting another request. */
    public const MARGIN = 0.05;

    /** @param array<string, Lane> $lanes */
    public function __construct(
        private readonly array $lanes,
        private readonly Spool $spool,
        private readonly Clock $clock,
        private readonly Alerts $alerts,
    ) {
    }

    /** One more item in a queue. When full, it throws away the lowest-priority ones, with a warning. */
    public function push(string $lane, string $data, int $priority): void
    {
        $dropped = $this->lanes[$lane]->push($data, $priority, $this->clock->now());
        // a lost trace does not warn: they come in bulk, and there is nothing the app can do
        if ($dropped === 0 || $lane === 'traces') {
            return;
        }
        $this->alerts->alert('dropped:' . $lane, $lane === 'metrics'
            ? 'the metrics queue is full (is Fita not answering?): ' . $dropped . ' items dropped.'
            : 'the ' . $lane . ' queue is full (is Fita not answering?): ' . $dropped . ' items dropped, lowest level first.');
    }

    /**
     * The next batch from a list of items, in the size and shape of the `$lane` queue (see `Lane::batch`).
     *
     * @param list<string> $items
     * @return array{0: string, 1: list<string>}
     */
    public function batch(string $lane, array &$items): array
    {
        return $this->lanes[$lane]->batch($items);
    }

    public function isEmpty(): bool
    {
        foreach ($this->lanes as $lane) {
            if ($lane->size() > 0) {
                return false;
            }
        }

        return true;
    }

    /** Does any queue have a batch ready to go? */
    public function due(float $now): bool
    {
        foreach ($this->lanes as $lane) {
            if ($lane->due($now)) {
                return true;
            }
        }

        return false;
    }

    /**
     * Sends what is in memory, up to the deadline. With `$force`, sends everything; without it, only the ready
     * batches. With `$wait`, waits for the next attempt, if it fits before the deadline. Returns `true` if the
     * queues were emptied.
     *
     * With curl, the queues go out in parallel: each round takes the next batch of each one (of the errors, up to 20),
     * and lasts as long
     * as the slowest request, not the sum of them all. Without it, one after another. Each queue follows its own
     * rules: the backoff after a failure (1 s, 2 s, 4 s… or the `Retry-After`), the rejection that is not
     * repeated, and the redirect treated as a rejection. The backoff holds for every process on this machine
     * (`Spool`).
     */
    public function pump(Api $api, float $deadline, bool $force, bool $wait): bool
    {
        $this->spool->refresh();
        foreach ($this->lanes as $name => $lane) {
            $lane->holdUntil($this->spool->wakeAt($name));
        }
        while (($now = $this->clock->now()) < $deadline - self::MARGIN) {
            [$jobs, $wake] = $this->next($now, $force, $api->parallel());
            if ($jobs !== []) {
                $this->settle($api, $jobs, $api->post($jobs, $deadline - $now, $this->spool->failing()));
            } elseif ($force && $wait && $wake < $deadline - 2 * self::MARGIN) {
                $this->clock->sleep($wake - $now);
            } else {
                break;
            }
        }

        return $this->isEmpty();
    }

    /**
     * The batches of the next round, and when the first of the waiting queues can try again.
     *
     * @return array{0: list<Job>, 1: float}
     */
    private function next(float $now, bool $force, bool $together): array
    {
        $jobs = [];
        // with Fita silent, or without curl, one request alone: one timeout, not the sum of them all
        $alone = !$together || $this->spool->room(null, 2) === 1;
        $wake = INF;
        foreach ($this->lanes as $name => $lane) {
            if ($lane->size() > 0 && $now < $lane->wakeAt()) {
                $wake = min($wake, $lane->wakeAt());
                continue;
            }
            if (!$force && !$lane->due($now)) {
                continue;
            }
            $most = $alone || !$lane->together ? 1 : $this->spool->room($name, Lane::ERRORS_AT_ONCE);
            foreach ($lane->take($most) as [$body, $count]) {
                $jobs[] = ['lane' => $name, 'body' => $body, 'count' => $count];
            }
            if ($alone && $jobs !== []) {
                break;
            }
        }

        return [$jobs, $wake];
    }

    /**
     * What to do with each batch of the round: it leaves the queue (sent or rejected), or waits for next time.
     *
     * @param list<Job> $jobs
     * @param array<int, Verdict> $verdicts
     */
    private function settle(Api $api, array $jobs, array $verdicts): void
    {
        $now = $this->clock->now();
        if (Api::nobodyAnswered($verdicts)) {
            $this->spool->failed(null, null, $now);
            $wake = 0.0;
            foreach (array_unique(array_column($jobs, 'lane')) as $name) {
                $this->lanes[$name]->failed(null, $now);
                $wake = max($wake, $this->lanes[$name]->wakeAt());
            }
            // the other queues wait too
            foreach ($this->lanes as $lane) {
                $lane->holdUntil($wake);
            }

            return;
        }
        /** @var array<string, int> $kept how many items of each queue stay, from its start */
        $kept = [];
        /** @var array<string, float|null> $again the queues that try again, and the wait Fita asked for */
        $again = [];
        foreach ($jobs as $i => ['lane' => $name, 'count' => $count]) {
            $verdict = $verdicts[$i];
            $kept[$name] ??= 0;
            if ($verdict['retry']) {
                $kept[$name] += $count;
                $again[$name] = $verdict['after'] === null ? $again[$name] ?? null : max($verdict['after'], $again[$name] ?? 0.0);
                continue;
            }
            $this->lanes[$name]->remove($kept[$name], $count);
            if (!$verdict['ok']) {
                $api->refused($name, $verdict['status'], $verdict['code']);
            }
        }
        // the wait grows once per queue and round, not once per request that failed in it
        foreach (array_keys($kept) as $name) {
            if (array_key_exists($name, $again)) {
                $this->spool->failed($name, $again[$name], $now);
                $this->lanes[$name]->failed($again[$name], $now);
            } else {
                $this->spool->succeeded($name);
                $this->lanes[$name]->settled($now);
            }
        }
    }

    /** What is in memory goes to disk: the next request, or another process, sends it. */
    public function park(): void
    {
        $dropped = 0;
        foreach ($this->lanes as $name => $lane) {
            $dropped += $this->spool->append($name, $lane->drainItems());
        }
        if ($dropped > 0) {
            $this->alerts->alert(
                'dropped:spool',
                $this->spool->available()
                    ? 'the queue stored on disk is full or could not be written: ' . $dropped . ' items dropped, logs first.'
                    : 'Fita did not answer in time, and without the SDK directory nothing can be kept for later: ' . $dropped . ' items dropped.',
            );
        }
    }
}
