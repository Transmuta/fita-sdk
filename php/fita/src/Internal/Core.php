<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The parts of the running SDK, put together once by `init`. Before that, the client has none of these, and
 * no call does anything.
 *
 * The path of a log: `Recorder` builds and redacts it, `Delivery` keeps it in the in-memory queue, and
 * `Flusher` decides when to send: directly (`Delivery::pump`) or through the disk (`Spool` and `Shipper`).
 * Only `Api` talks to Fita.
 *
 * Every part is created here, not when it is first used: at the end of a process that ran out of memory, or
 * in the middle of a signal, is no time to load a class.
 *
 * Each part keeps only what it uses. The whole `Settings` lives in two places, here and in `Recorder`: it
 * holds `before_send`, which can reach the entire app, and a dump of the client (a `var_export`, a
 * framework's error page) would write it again for each copy. `DumpTest` has the limit.
 *
 * @internal
 */
final class Core
{
    public readonly Recorder $recorder;
    public readonly Flusher $flusher;
    public readonly ProcessHooks $hooks;

    /** @param 'web'|'cli' $mode */
    public function __construct(public readonly Settings $settings, Http $http, Clock $clock, Alerts $alerts, Guard $guard, Scopes $scopes, string $mode)
    {
        $store = $settings->store;
        // the disk cap never goes below 1 MB: it is split into files, and a smaller cap would throw away what
        // has just come in
        $spool = new Spool($store, max($settings->bufferBytes, 1024 * 1024));
        $this->recorder = new Recorder($settings, $scopes, $clock, $alerts, $this->queue(...));
        $this->flusher = new Flusher(
            $mode,
            $settings->finishRequest,
            $store,
            $guard,
            $clock,
            new Api($settings->key, $settings->host, $settings->env, $http, $clock, $alerts),
            new Delivery(Lane::all($settings->bufferBytes, $settings->batch), $spool, $clock, $alerts),
            $spool,
            new Shipper($spool, $clock),
            new Meter($settings, $mode, $clock, $alerts, $guard),
            new FlagDecider(
                new FlagRules($store, $clock, $settings->flagsInterval, $settings->dryRun, $alerts),
                new Cohorts($store, $clock),
                $scopes,
                $this->recorder->event(...),
                $store,
                $clock,
                $alerts,
            ),
        );
        $this->hooks = new ProcessHooks($guard);
    }

    /** What `Recorder` built goes to the queue. It is created before `Flusher`, which uses it for flag exposures. */
    private function queue(string $lane, string $body, int $priority): void
    {
        $this->flusher->queue($lane, $body, $priority);
    }

    /**
     * What shows up in a `var_dump` or a `print_r` of the client. Both also open the `$this` of each closure,
     * which `var_export` does not, and through them the parts reach one another: this summary breaks that loop.
     *
     * @return array<string, mixed>
     */
    public function __debugInfo(): array
    {
        return ['settings' => $this->settings];
    }
}
