<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * When to send. PHP has no background thread, so sending hitches a ride on the moments when nobody is
 * waiting for it:
 *
 * - **on the command line**, on the first call after the batch became ready (`tick`) and at the end of the
 *   process;
 * - **on the web**, only at the end of the request, with the response already delivered: one request at a time
 *   sends for all of them (`Shipper`), and the others just write theirs to disk.
 *
 * Each of those moments has a short timeout, and what did not go out in it stays on disk for the next one.
 *
 * It owns everything that takes part in sending. The parts do not keep one another: each one receives, at the
 * time of use, the `Api` or the queue it needs (`Core` explains why).
 *
 * @internal
 */
final class Flusher
{
    /** The timeout for sending at the end of the process or request. */
    private const EXIT_WAIT = 2.0;

    /** The timeout for a send in the middle of the work, and for the flag questions. */
    private const INLINE_WAIT = 2.0;

    /** Without the directory and without APCu, nothing tells a request that Fita is down: each one waits little. */
    private const BLIND = 0.5;

    /** The process is ending: no new call sends anything on its own. */
    private bool $ending = false;

    /**
     * @param 'web'|'cli' $mode
     * @param bool $finishRequest delivers the response before sending, at the end of the request
     */
    public function __construct(
        private readonly string $mode,
        private readonly bool $finishRequest,
        private readonly Store $store,
        private readonly Guard $guard,
        private readonly Clock $clock,
        private readonly Api $api,
        private readonly Delivery $delivery,
        private readonly Spool $spool,
        private readonly Shipper $shipper,
        public readonly Meter $meter,
        public readonly FlagDecider $flags,
    ) {
    }

    /**
     * Puts a ready body in the queue.
     *
     * @param bool $tick also sends whatever is already due
     */
    public function queue(string $lane, string $body, int $priority, bool $tick = true): void
    {
        $this->delivery->push($lane, $body, $priority);
        if ($tick) {
            $this->tick();
        }
    }

    /**
     * On the command line (a long script, a queue, a worker), the ready batch goes out on the first call after
     * 1 s, 500 items or 1 MB, and the flag rules are refreshed on the first call after 30 s: this plays the role
     * of the background thread in the other SDKs, with a 2 s timeout for all of it: with Fita silent, the call waits
     * for one answer, not for one of each kind. On the web, nothing is sent in the middle
     * of the request.
     */
    public function tick(): void
    {
        if ($this->mode !== 'cli' || $this->ending) {
            return;
        }
        $now = $this->clock->now();
        $this->meter->close(false, $this->delivery, $this->spool);
        if ($this->delivery->due($now)) {
            $this->delivery->pump($this->api, $now + self::INLINE_WAIT, false, false);
        }
        // the flag rules are refreshed here, once every 30 s, and not in the middle of `flag`
        $this->askFlags($now + self::INLINE_WAIT, true);
    }

    /** The user's cohorts and the rules, with what is left of the time, and only if somebody answers. */
    private function askFlags(float $deadline, bool $rules): void
    {
        if ($this->spool->open($this->clock->now()) === []) {
            // nobody answered just now: not worth waiting again
            return;
        }
        $this->flags->cohorts->ask($this->api, $deadline);
        $left = $deadline - $this->clock->now();
        if ($rules && $left > Delivery::MARGIN) {
            $this->flags->rules->refresh($this->api, $left);
        }
    }

    /**
     * Sends what was collected, up to the timeout. `true` if everything went out.
     *
     * @param bool $closing the app asked for it (`flush`): closes the metrics period and waits for another
     *        attempt. Without it, this is the end of a job, and nobody waits for Fita to come back: what is
     *        left goes out in the next one
     */
    public function flush(float $timeout, bool $closing): bool
    {
        // the spans that were waiting for `init` enter the queue first
        Bridge::tell(static fn (TracingBridge $t) => $t->flush(false));
        $deadline = $this->clock->now() + max(0.0, $timeout);
        if ($this->mode === 'web') {
            $done = $this->finishWeb($deadline);
        } else {
            $this->meter->close($closing, $this->delivery, $this->spool);
            $done = $this->delivery->pump($this->api, $deadline, true, $closing);
            $this->shipper->ship($this->api, $this->delivery, $deadline, $closing);
            $this->flags->cohorts->ask($this->api, $deadline);
        }
        $this->store->persist();

        return $done;
    }

    /** Waits for the flag rules (see `FlagRules::waitFor`). */
    public function waitForRules(float $timeout): bool
    {
        return $this->flags->rules->waitFor($this->api, $timeout, $this->mode === 'web');
    }

    /** The last send, asked for by the app. `true` if nothing was left behind. */
    public function close(float $timeout): bool
    {
        if ($this->mode === 'cli') {
            // on the command line, `close` also sends the totals of the pages, without waiting for their minute
            $this->guard->run('close', null, fn () => $this->meter->closePages(true, $this->spool));
        } else {
            $this->meter->endRequest(Meter::sentStatus());
        }
        $done = $this->guard->run('flush', false, fn (): bool => $this->flush($timeout, true));
        if ($this->mode === 'cli' && $this->spool->waiting()) {
            // what the pages left is still on disk
            $done = false;
        }
        // what did not go out is kept for next time
        $this->guard->run('close', null, $this->delivery->park(...));
        $this->flags->close();

        return $done;
    }

    /**
     * The normal end of the process, or of the request.
     *
     * @param \Closure(): void $first what still enters the queue before anything else (the fatal error)
     */
    public function atShutdown(\Closure $first): void
    {
        $this->ending = true;
        $before = null;
        if ($this->mode === 'web') {
            $this->meter->endRequest(Meter::sentStatus());
            // `finishWeb` explains it; here, until what the SDK remembers between requests is written
            $before = ignore_user_abort(true);
        }
        $this->guard->run('shutdown', null, function () use ($first): void {
            $first();
            $this->flags->rules->read();
            Bridge::tell(static fn (TracingBridge $t) => $t->flush(true));
            if ($this->mode === 'web') {
                $this->meter->storeCalls();
                if ($this->finishRequest && $this->hasWork()) {
                    self::deliverResponse();
                }
            }
            // before the send, which can take its 2 s: the user's next request must already see what this one counted
            $this->store->persist();
            $this->drain();
            $this->store->persist();
        });
        if ($before !== null) {
            ignore_user_abort((bool) $before);
        }
    }

    /** The end by a signal: only the send, because the process dies right after. */
    public function atSignal(): void
    {
        $this->ending = true;
        $this->guard->hold($this->drain(...));
    }

    /** The response goes out now, and sending does not delay the client. Outside FPM and LiteSpeed, there is no way. */
    private static function deliverResponse(): void
    {
        if (function_exists('fastcgi_finish_request')) {
            @fastcgi_finish_request();
        } elseif (function_exists('litespeed_finish_request')) {
            @litespeed_finish_request();
        }
    }

    /** Is there anything that needs the network? With nothing, the response stays with the app. */
    private function hasWork(): bool
    {
        return !$this->delivery->isEmpty()
            || $this->meter->isDue()
            || $this->flags->cohorts->isPending()
            || $this->spool->waiting($this->spool->open($this->clock->now()))
            || $this->flags->rules->isStale();
    }

    /** The end of the process: sends what it can up to the deadline, and keeps what is left. */
    private function drain(): void
    {
        $deadline = $this->clock->now() + self::EXIT_WAIT;
        if ($this->mode === 'web') {
            $this->finishWeb($deadline);

            return;
        }
        $this->meter->close(true, $this->delivery, $this->spool);
        // the command (the scheduler) sends the period the site let expire, idle with no requests
        $this->meter->closePages(false, $this->spool);
        if (!$this->delivery->pump($this->api, $deadline, true, true)) {
            $this->delivery->park();
        }
        $this->shipper->ship($this->api, $this->delivery, $deadline, true);
    }

    /**
     * The end of a request. What it collected goes to disk, which does not depend on the network, and one
     * request at a time sends for all of them: with Fita slow or down, at most one process of the site waits for
     * it (`Spool`).
     *
     * The `ignore_user_abort` is there because, with the response already delivered, the first warning that the
     * app or PHP writes to the error log makes PHP think the client is gone, and end the process in the middle
     * of sending.
     */
    private function finishWeb(float $deadline): bool
    {
        $before = ignore_user_abort(true);
        try {
            $this->meter->close(false, $this->delivery, $this->spool);
            $shared = $this->spool->available() || $this->store->usesApcu();
            if ($this->spool->available()) {
                $this->delivery->park();
                $this->shipper->ship($this->api, $this->delivery, $deadline, false);
                $done = !$this->spool->waiting();
            } else {
                $done = $this->delivery->pump($this->api, min($deadline, $this->clock->now() + ($shared ? self::EXIT_WAIT : self::BLIND)), true, false);
                if (!$done) {
                    $this->delivery->park();
                    if (!$shared) {
                        // Fita did not answer just now: not worth waiting again for the rules
                        return false;
                    }
                }
            }
            $this->askFlags($shared ? $deadline : min($deadline, $this->clock->now() + self::BLIND), $this->ending);

            return $done;
        } finally {
            ignore_user_abort((bool) $before);
        }
    }
}
