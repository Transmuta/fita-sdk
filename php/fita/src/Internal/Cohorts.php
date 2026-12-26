<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * A flag's "cohort" rule, which only Fita can answer: who is in each cohort does not come with the rules.
 *
 * Each user's answer is good for 60 s, and until it arrives the flag is decided without the cohort (the
 * cohort rule does not match). The question goes out at the end of the request (or, on the command line, on
 * the next call), never in the middle of `flag`.
 *
 * @internal
 */
final class Cohorts
{
    private const TTL = 60;

    /** The names in the `Store`: the answers (and the lock of whoever asks) and the backoff after a failure. */
    private const ANSWERS = 'cohorts';
    private const STATE = 'cohorts-state';

    /** How many users can wait to be asked about, how many go at a time, and how many answers are kept. */
    private const MAX_PENDING = 100;
    private const MAX_ASKED = 10;
    private const MAX_KEPT = 1000;

    /** @var array<string, array{0: float, 1: array<mixed>}> by context: when it arrived, and the answer for each flag */
    private array $answers = [];

    /** @var array<string, array<string, mixed>> the contexts to ask about */
    private array $pending = [];
    private bool $wasRead = false;

    public function __construct(private readonly Store $store, private readonly Clock $clock)
    {
    }

    /** Is there a user without an answer, or with an expired one? */
    public function isPending(): bool
    {
        return $this->pending !== [];
    }

    /**
     * The answer is for the whole context: the same user on another plan or device may be in other cohorts.
     *
     * @param array<string, mixed> $context
     */
    private static function slot(array $context): string
    {
        return hash('sha256', Errors::json($context));
    }

    /**
     * Is what `answer` says the last word: Fita has already answered about this user, or nobody is signed in?
     *
     * @param array<string, mixed> $context
     */
    public function knows(array $context): bool
    {
        return !isset($context['id']) || isset($this->answers[self::slot($context)]);
    }

    /**
     * What Fita answered about this flag for this user, even if expired. Marks the user to be asked about if
     * there is no answer yet, or if it has expired.
     *
     * @param array<string, mixed> $context the user; without `id`, there is no cohort
     * @return array{variant: string, value: string}|null
     */
    public function answer(string $flag, array $context): ?array
    {
        $id = $context['id'] ?? null;
        if (!is_string($id) || $id === '') {
            return null;
        }
        $this->read();
        $slot = self::slot($context);
        $cached = $this->answers[$slot] ?? null;
        if (($cached === null || $cached[0] <= $this->clock->now() - self::TTL) && count($this->pending) < self::MAX_PENDING) {
            $this->pending[$slot] = $context;
        }
        $value = $cached[1][$flag] ?? null;

        return is_array($value) && is_string($value['variant'] ?? null)
            ? ['variant' => $value['variant'], 'value' => is_string($value['value'] ?? null) ? $value['value'] : '']
            : null;
    }

    /** Asks Fita about the waiting users, up to the deadline. */
    public function ask(Api $api, float $deadline): void
    {
        if ($this->pending === []) {
            return;
        }
        $pending = $this->pending;
        $this->pending = [];
        // one request at a time, and none while Fita is not answering: the user's next visit asks again
        $state = $this->store->read(self::STATE) ?? [];
        $backoff = is_numeric($state['backoff'] ?? null) ? (float) $state['backoff'] : 0.0;
        if (is_numeric($state['next'] ?? null) && (float) $state['next'] > $this->clock->now()) {
            return;
        }
        if (!$this->store->lock(self::ANSWERS)) {
            return;
        }
        $testing = $backoff > 0;
        $changed = false;
        foreach (array_slice($pending, 0, self::MAX_ASKED, true) as $slot => $context) {
            $left = $deadline - $this->clock->now();
            if ($left < 0.2) {
                break;
            }
            $res = $api->flagsOf($context, min(Api::PATIENCE, $left), $testing);
            $down = $res['status'] === 0 || $res['status'] === 429 || $res['status'] >= 500;
            if ($down || $backoff > 0) {
                $backoff = $down ? Lane::nextBackoff($backoff) : 0.0;
                $this->store->write(self::STATE, ['backoff' => $backoff, 'next' => $down ? $this->clock->now() + $backoff : 0.0], 3600);
            }
            if ($down) {
                break;
            }
            if ($res['status'] >= 200 && $res['status'] < 300) {
                $parsed = json_decode($res['body'], true);
                $flags = is_array($parsed) && is_array($parsed['flags'] ?? null) ? $parsed['flags'] : [];
                $this->answers[$slot] = [$this->clock->now(), $flags];
                $changed = true;
            }
        }
        if ($changed) {
            $valid = array_filter($this->answers, fn (array $e): bool => $e[0] > $this->clock->now() - self::TTL);
            $this->answers = array_slice($valid, -self::MAX_KEPT, null, true);
            $this->store->write(self::ANSWERS, $this->answers, self::TTL);
        }
        $this->store->unlock(self::ANSWERS);
    }

    /** Reads the answers another request left, only once per process. */
    private function read(): void
    {
        if ($this->wasRead) {
            return;
        }
        $this->wasRead = true;
        foreach ($this->store->read(self::ANSWERS) ?? [] as $slot => $entry) {
            if (is_string($slot) && is_array($entry) && is_numeric($entry[0] ?? null) && is_array($entry[1] ?? null)) {
                $this->answers[$slot] = [(float) $entry[0], $entry[1]];
            }
        }
    }
}
