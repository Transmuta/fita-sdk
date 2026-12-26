<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The flag rules for this environment: in memory, kept from one request to the next (`Store`) and refreshed
 * from Fita every 30 s, by one process at a time across the machine.
 *
 * @internal
 *
 * @phpstan-type Flag array<string, mixed>
 */
final class FlagRules
{
    /** The name in the `Store`, which is also that of the lock of whoever fetches. */
    private const NAME = 'rules';

    private const SCHEMA = 1;

    /** Stored rules are good for a week: with Fita down, the last decision is better than the `fallback`. */
    private const KEPT = 7 * 86400;

    /** After the key is rejected, waits 5 min: it will not fix itself. */
    private const REFUSED_WAIT = 300.0;

    /** @var array<string, Flag>|null as Fita delivers them (`Flags::isFlagRules`), by name */
    private ?array $rules = null;
    private ?string $etag = null;

    /** When to fetch again. */
    private float $next = 0.0;

    /** The backoff from the last failure (0 without a failure). */
    private float $backoff = 0.0;
    private bool $wasRead = false;

    /**
     * @param float $interval how often they are refreshed, in seconds
     * @param bool $dryRun in `development`, nobody fetches them
     */
    public function __construct(private readonly Store $store, private readonly Clock $clock, private readonly float $interval, private readonly bool $dryRun, private readonly Alerts $alerts)
    {
    }

    /**
     * The rules of a flag, from what is in memory. Never fetches: `flag` answers right away.
     *
     * @return Flag|null
     */
    public function get(string $name): ?array
    {
        $this->read();

        return $this->rules[$name] ?? null;
    }

    /** @return array<string, Flag> */
    public function all(): array
    {
        $this->read();

        return $this->rules ?? [];
    }

    /** Reads the ones another request left, only once per process. */
    public function read(): void
    {
        if ($this->wasRead) {
            return;
        }
        $this->wasRead = true;
        $this->absorb();
    }

    /** Is it past time to refresh? */
    public function isStale(): bool
    {
        return !$this->dryRun && $this->clock->now() >= $this->next;
    }

    /**
     * Refreshes the rules if it is past time, one request at a time across the machine (the others carry on with
     * the stored rules).
     */
    public function refresh(Api $api, float $timeout): void
    {
        $this->read();
        if (!$this->isStale() || !$this->store->lock(self::NAME)) {
            return;
        }
        try {
            // another request may have just fetched them
            $this->absorb();
            if ($this->isStale()) {
                $this->fetch($api, $timeout);
            }
        } finally {
            $this->store->unlock(self::NAME);
        }
    }

    /**
     * Waits for the rules for up to `$timeout` seconds: `true` if they are in memory.
     *
     * @param bool $web on the web, whoever has just seen Fita down answers for everyone: no other request waits
     *        for the same answer
     */
    public function waitFor(Api $api, float $timeout, bool $web): bool
    {
        if ($this->dryRun) {
            return false;
        }
        $this->read();
        if ($this->rules !== null) {
            return true;
        }
        if ($web && $this->backoff > 0 && $this->clock->now() < $this->next) {
            return false;
        }
        $deadline = $this->clock->now() + max(0.0, $timeout);
        $wait = 0.5;
        while (($left = $deadline - $this->clock->now()) > Delivery::MARGIN) {
            if ($this->fetch($api, $left)) {
                return true;
            }
            $left = $deadline - $this->clock->now();
            if ($left <= Delivery::MARGIN) {
                return false;
            }
            $this->clock->sleep(min($wait, $left));
            $wait = min($wait * 2, 4.0);
        }

        return false;
    }

    /**
     * Fetches the rules and sets when to fetch again. Returns `true` if there are rules in memory afterwards.
     */
    private function fetch(Api $api, float $timeout): bool
    {
        $now = $this->clock->now();
        // ±10%, so that the servers of one app do not all ask at the same time
        $interval = $this->interval * (0.9 + mt_rand() / mt_getrandmax() * 0.2);
        $res = $api->rules($this->rules !== null ? $this->etag : null, $timeout, $this->backoff > 0);
        $status = $res['status'];
        if ($status === 304 && $this->rules !== null) {
            $this->next = $now + $interval;
            $this->backoff = 0.0;
        } elseif ($status >= 200 && $status < 300 && json_decode($res['body']) !== null) {
            $rules = self::fromAnswer($res['body']);
            if ($rules === null) {
                // the last rules stay with their own ETag: this answer's would turn the next one into a 304
                $this->alerts->alert('flags:schema', 'the flag rules came in a shape this version does not know, and the last ones stay: update fita-sh/fita.');
            } else {
                $this->rules = $rules;
                $this->etag = $res['headers']['etag'] ?? null;
            }
            $this->next = $now + $interval;
            $this->backoff = 0.0;
        } elseif ($status === 401 || $status === 403) {
            $api->refused('flags', $status, 'flags');
            $this->next = $now + self::REFUSED_WAIT;
        } else {
            $this->backoff = Lane::nextBackoff($this->backoff);
            $this->next = $now + $this->backoff;
        }
        $this->store->write(self::NAME, [
            'flags' => $this->rules,
            'etag' => $this->etag,
            'next' => $this->next,
            'backoff' => $this->backoff,
        ], self::KEPT);

        return $this->rules !== null;
    }

    /**
     * The rules in Fita's answer, by name, or `null` in a shape this version does not know (`contract/flag_rules.json`):
     * only `schema` 1, which a Fita from before the field does not say.
     *
     * @return array<string, Flag>|null
     */
    public static function fromAnswer(string $body): ?array
    {
        $parsed = json_decode($body);
        if (!$parsed instanceof \stdClass || (property_exists($parsed, 'schema') && $parsed->schema !== self::SCHEMA)) {
            return null;
        }

        return self::valid(((array) json_decode($body, true))['flags'] ?? null);
    }

    /** Puts what is stored into effect, if there is anything. */
    private function absorb(): void
    {
        $saved = $this->store->read(self::NAME);
        if ($saved === null) {
            return;
        }
        if (is_array($saved['flags'] ?? null)) {
            $this->rules = self::valid($saved['flags']);
        }
        $this->etag = is_string($saved['etag'] ?? null) ? $saved['etag'] : $this->etag;
        $this->next = is_numeric($saved['next'] ?? null) ? (float) $saved['next'] : 0.0;
        $this->backoff = is_numeric($saved['backoff'] ?? null) ? (float) $saved['backoff'] : 0.0;
    }

    /**
     * The flags with the right shape, by name: Fita sends them in a list, and the `Store` keeps the map.
     *
     * @return array<string, Flag>
     */
    private static function valid(mixed $flags): array
    {
        $out = [];
        foreach (is_array($flags) ? $flags : [] as $flag) {
            if (Flags::isFlagRules($flag)) {
                $out[$flag['key']] = $flag;
            }
        }

        return $out;
    }
}
