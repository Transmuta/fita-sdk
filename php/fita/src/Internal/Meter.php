<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The client's metrics, from the call to the queue: the ones from `Fita::metric` and the request duration.
 *
 * Where the totals of the minute live depends on how long the process lives. In a long-running process, in its
 * memory (`Metrics`). On the web, the process dies with the request: its calls go to a file that all of them
 * share (`MetricsFile`), and whoever finds the minute complete closes it.
 *
 * @internal
 *
 * @phpstan-import-type Call from Metrics
 * @phpstan-import-type Period from MetricsFile
 */
final class Meter
{
    /** How many points go in one queue item. */
    private const ITEM_POINTS = 500;

    /** How many calls a request collects before taking them to disk along the way. */
    private const CALLS = 1000;

    /** A request that started more than a day ago is a wrong clock. */
    private const LONGEST_REQUEST = 86400;

    private ?Metrics $sum = null;
    private ?MetricsFile $file = null;

    /** The start of the in-memory period, and its last call. */
    private float $start;
    private float $last;

    /** @var list<Call> the ones from this request, not yet on disk */
    private array $calls = [];

    /** The file has something to close or add up (`close` does it). */
    private bool $due = false;

    /** @var array{method: mixed, start: float, route: ?string}|null the request being measured */
    private ?array $request = null;

    private readonly Redact $policy;
    private readonly Routine $routine;
    private readonly bool $dryRun;

    /** Does it measure requests? In `app`, only the ones from `Fita::metric` are sent. */
    private readonly bool $measuresRequests;

    /** @var array<string, string> who the metrics belong to */
    private readonly array $resource;

    /**
     * @param Settings $settings only read here
     * @param 'web'|'cli' $mode
     */
    public function __construct(
        Settings $settings,
        string $mode,
        private readonly Clock $clock,
        private readonly Alerts $alerts,
        private readonly Guard $guard,
    ) {
        $this->policy = $settings->policy;
        $this->routine = $settings->routine;
        $this->dryRun = $settings->dryRun;
        $this->measuresRequests = $settings->metrics === 'all';
        $this->resource = self::resource($settings);
        $this->start = $this->last = $this->clock->now();
        if ($settings->metrics === 'off') {
            return;
        }
        $dir = $settings->store->dir();
        if ($dir !== null) {
            $this->file = new MetricsFile($dir, $settings->store->scope(), $this->resource, $alerts->alert(...));
        }
        if ($mode === 'cli') {
            $this->sum = new Metrics($alerts->alert(...), $this->start);
        } elseif (isset($_SERVER['REQUEST_METHOD'])) {
            // on the web, the request has already started: it counts from the moment PHP received it
            $this->beginRequest($_SERVER['REQUEST_METHOD'], $_SERVER['REQUEST_TIME_FLOAT'] ?? null, $_SERVER['REQUEST_URI'] ?? null);
        }
    }

    /** Redacts the call and adds it up (in a long-running process) or joins it to this request's. */
    public function record(mixed $name, mixed $value, mixed $labels, mixed $type, mixed $unit): void
    {
        if ($this->sum === null && $this->file === null) {
            return;
        }
        $call = Metrics::call($this->policy, $this->alerts->alert(...), $name, $value, $labels, $type, $unit);
        if ($call === null) {
            return;
        }
        if ($this->sum !== null) {
            $this->sum->add($call);
            $this->last = $this->clock->now();

            return;
        }
        $this->calls[] = $call;
        if (count($this->calls) >= self::CALLS) {
            $this->storeCalls();
        }
    }

    /** Takes this request's calls to the totals of the period, on disk. */
    public function storeCalls(): void
    {
        $calls = $this->calls;
        $this->calls = [];
        if ($this->file !== null && $this->file->append($calls, $this->clock->now())) {
            $this->due = true;
        }
    }

    /** Is there a period from the pages to close or add up? */
    public function isDue(): bool
    {
        return $this->due;
    }

    /**
     * Closes the period that has completed 60 s and puts the points in the queue. In a long-running process,
     * `$force` closes it early (the app's `flush`, the end of the process). On the web, never: one send per
     * request would be one point per request.
     *
     * @param Delivery $delivery the queue for this process's totals
     * @param Spool $spool the queue for the pages' totals
     */
    public function close(bool $force, Delivery $delivery, Spool $spool): void
    {
        if ($this->sum === null) {
            $this->storeCalls();
            if ($this->due) {
                $this->due = false;
                $this->closePages(false, $spool);
            }

            return;
        }
        $now = $this->clock->now();
        if (!$force && $now - $this->start < Metrics::INTERVAL) {
            return;
        }
        $points = $this->sum->drain($now);
        $start = $this->start;
        $this->start = $now;
        if ($points === []) {
            return;
        }
        foreach ($this->items(['points' => $points, 'start' => $start, 'end' => $this->last, 'resource' => $this->resource]) as $item) {
            $delivery->push('metrics', $item, 1);
        }
    }

    /**
     * Closes the period the pages added up on disk, if it has expired; with `$force`, even if it has not. The
     * period goes to the queue on disk, and only when the queue accepts it do the totals leave the file.
     */
    public function closePages(bool $force, Spool $spool): void
    {
        $this->file?->settle(
            $this->clock->now(),
            $force,
            /** @param Period $period */
            fn (array $period): bool => $spool->append('metrics', $this->items($period)) === 0,
        );
    }

    /**
     * Starts measuring a request, with the `$start` the server gave it, if that is usable. The health probe and a static
     * file (`Routine`) are not measured.
     */
    public function beginRequest(mixed $method, mixed $start, mixed $path): void
    {
        $this->request = null;
        if (!$this->measuresRequests || $this->routine->covers($method, $path)) {
            return;
        }
        $now = $this->clock->now();
        $start = is_numeric($start) ? (float) $start : $now;
        $this->request = ['method' => $method, 'start' => $start <= $now && $start > $now - self::LONGEST_REQUEST ? $start : $now, 'route' => null];
    }

    /** The route template of the request being measured. */
    public function route(string $template): void
    {
        if ($this->request !== null) {
            $this->request['route'] = $template;
        }
    }

    /** The response is out: records the duration, once per request. No status means the client gave up first. */
    public function endRequest(?int $status): void
    {
        $request = $this->request;
        $this->request = null;
        if ($request === null) {
            return;
        }
        $this->guard->run('requests', null, fn () => $this->record(
            'http.server.request.duration',
            max(0.0, $this->clock->now() - $request['start']),
            Metrics::requestLabels($request['method'], $request['route'], $status),
            'histogram',
            's',
        ));
    }

    /** The status PHP sent, for a request that no framework finished. */
    public static function sentStatus(): ?int
    {
        if (connection_aborted() === 1 && !headers_sent()) {
            return null;
        }
        $status = http_response_code();

        return is_int($status) ? $status : null;
    }

    /**
     * The app and the machine, under OpenTelemetry names.
     *
     * @return array<string, string>
     */
    private static function resource(Settings $settings): array
    {
        return array_filter([
            'service.name' => $settings->service,
            'deployment.environment.name' => $settings->env,
            'service.version' => (string) $settings->release,
            'host.name' => Metrics::serverless() ? '' : $settings->serverName,
        ], static fn (string $v): bool => $v !== '');
    }

    /**
     * The queue items of a period. In `development`, none: only the message.
     *
     * @param Period $period
     * @return list<string>
     */
    private function items(array $period): array
    {
        if ($this->dryRun) {
            $this->alerts->print('(development, not sent) ' . count($period['points']) . ' metrics');

            return [];
        }

        return array_map(
            static fn (array $points): string => Metrics::payload($points, $period['start'], $period['end'], $period['resource'], Settings::SDK),
            array_chunk($period['points'], self::ITEM_POINTS),
        );
    }
}
