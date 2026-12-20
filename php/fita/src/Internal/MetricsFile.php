<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The totals of the period on disk, for setups that serve each request in a process of its own (PHP-FPM,
 * mod_php): the process dies every time, and its memory cannot be the accumulator.
 *
 * In the SDK's directory (`Store`), there are two files per service and version:
 *
 * - `….sum`: one line per request, with its calls already redacted. Each request only **appends its line at
 *   the end**, with the file's lock (`flock`), so the cost does not grow with the number of series. The first
 *   line says when the period started and who it belongs to;
 * - `….state`: what carries over from one period to the next (the type of each metric and the known series,
 *   which count toward the cap) and the partial totals of a busy period.
 *
 * The request that finds the period at 60 s closes it, after the response: it takes the file away with a
 * `rename` (the others already write to a new one), adds up the lines and delivers the points. If the file goes
 * over 1 MB before that, it only adds up what is there, and the period goes on.
 *
 * The file taken away (`….reading`) only leaves the disk after the points are in the queue (`$deliver`) and the
 * state is written. A process that dies halfway, or a queue that does not accept them, leaves it there, and the
 * next request starts from it: nothing in the period is lost, or counted twice.
 *
 * A damaged line (a process killed in the middle of the write, a full disk) is skipped, and the others count.
 * Nobody waits for the lock longer than 200 ms: one process stuck with it must not stop the site.
 *
 * @internal
 *
 * @phpstan-import-type Call from Metrics
 * @phpstan-import-type Point from Metrics
 * @phpstan-type Period array{points: list<Point>, start: float, end: float, resource: array<string, string>}
 * @phpstan-type Head array{start: float, id: string, resource: array<string, string>}
 */
final class MetricsFile
{
    private const COMPACT_BYTES = 1024 * 1024;
    private const MAX_BYTES = 8 * 1024 * 1024;
    /** How long an idle empty file (from an old version of the app) stays before it leaves the disk. */
    private const STALE = 3600;

    private readonly string $prefix;
    private readonly string $path;

    /**
     * @param array<string, string> $resource who the metrics belong to
     * @param \Closure(string, string): void $warn
     */
    public function __construct(string $dir, string $scope, private readonly array $resource, private readonly \Closure $warn)
    {
        $this->prefix = $dir . DIRECTORY_SEPARATOR . 'metrics-' . $scope . '-';
        $this->path = $this->prefix . substr(hash('sha256', Errors::json($resource)), 0, 12) . '.sum';
    }

    /**
     * Appends a request's calls. Returns `true` if there is something to close or add up (`settle` does it, after
     * the response).
     *
     * @param list<Call> $calls
     */
    public function append(array $calls, float $now): bool
    {
        if ($calls === []) {
            return false;
        }
        $file = Spool::openLocked($this->path);
        if ($file === null) {
            if (is_file($this->path) ? is_writable($this->path) : is_writable(dirname($this->path))) {
                ($this->warn)('metrics:lock', 'the metrics file is locked by another process: the ones from this request were not sent.');
            } else {
                ($this->warn)('metrics:disk', 'the metrics could not be written to the SDK directory: the ones from this request were not sent. Check the permission and the space, or use the cache_dir option.');
            }

            return false;
        }
        try {
            $size = Spool::size($file);
            if ($size > self::MAX_BYTES) {
                ($this->warn)('metrics:full', 'the metrics file is full, and nobody closed it: the ones from this request were not sent.');

                return true;
            }
            $text = '';
            $due = $size >= self::COMPACT_BYTES;
            if ($size === 0) {
                @chmod($this->path, 0600);
                $start = min($now, $this->openStart() ?? $now);
                $due = $now - $start >= Metrics::INTERVAL;
                $text = $this->header($start, $this->resource);
            } else {
                $head = self::parseHeader(fgets($file, 8192));
                // without a readable start, the file is damaged: close it now, with whatever can be read
                $due = $due || $head === null || $now - $head['start'] >= Metrics::INTERVAL || $head['start'] > $now + Metrics::INTERVAL;
                fseek($file, -1, SEEK_END);
                // the half-written line of a process that died does not take this one with it
                $text = fgetc($file) === "\n" ? '' : "\n";
            }
            $text .= Errors::json(['at' => $now, 'calls' => $calls]) . "\n";
            // PHP 8.2 warns when the disk does not even allow moving in the file, and the write is what answers for it
            @fseek($file, 0, SEEK_END);
            if (@fwrite($file, $text) !== strlen($text) || !@fflush($file)) {
                @ftruncate($file, $size);
                ($this->warn)('metrics:disk', 'the metrics could not be written to the SDK directory: the ones from this request were not sent. Check the permission and the space, or use the cache_dir option.');
            }

            return $due;
        } finally {
            // fclose releases the lock
            fclose($file);
        }
    }

    /**
     * Closes what has expired: this app's period, and the ones a previous version left. With `$force`, closes even
     * what has not reached 60 s yet.
     *
     * @param \Closure(Period): bool $deliver puts the points in the queue, and says whether it accepted them
     */
    public function settle(float $now, bool $force, \Closure $deliver): void
    {
        $paths = [];
        foreach (glob($this->prefix . '*.sum*') ?: [] as $path) {
            $paths[(string) preg_replace('/\.reading$/', '', $path)] = true;
        }
        foreach (array_keys($paths) as $path) {
            $this->settleOne($path, $now, $force, $deliver);
        }
        foreach (glob($this->prefix . '*.state') ?: [] as $state) {
            // the one from an old version of the app, with nothing to add up
            $path = substr($state, 0, -strlen('.state')) . '.sum';
            if ($path !== $this->path && !isset($paths[$path]) && $now - (float) @filemtime($state) > self::STALE) {
                @unlink($state);
            }
        }
    }

    /** @param \Closure(Period): bool $deliver */
    private function settleOne(string $path, float $now, bool $force, \Closure $deliver): void
    {
        $statePath = substr($path, 0, -strlen('.sum')) . '.state';
        $reading = $path . '.reading';
        $left = is_file($reading);
        if (!$left && (int) @filesize($path) === 0) {
            return;
        }
        $state = @fopen($statePath, 'c+b');
        if ($state === false) {
            return;
        }
        try {
            // one at a time: another process is already adding this file up
            if (!flock($state, LOCK_EX | LOCK_NB)) {
                return;
            }
            @chmod($statePath, 0600);
            $saved = json_decode((string) stream_get_contents($state), true);
            $saved = is_array($saved) ? $saved : [];
            // what a process that died left comes first
            if (is_file($reading) && !$this->read($reading, $state, $saved, $now, $force, $deliver)) {
                return;
            }
            if ($this->take($path, $reading, $saved, $now, $force)) {
                $this->read($reading, $state, $saved, $now, $force, $deliver);
            }
        } finally {
            fclose($state);
        }
    }

    /**
     * Takes the file away, holding its lock, if it is time.
     *
     * @param array<mixed> $saved
     */
    private function take(string $path, string $reading, array $saved, float $now, bool $force): bool
    {
        if ((int) @filesize($path) === 0 || ($file = Spool::openLocked($path)) === null) {
            return false;
        }
        try {
            $size = Spool::size($file);

            return $size > 0
                && ($size >= self::COMPACT_BYTES || $this->closing(self::parseHeader(fgets($file, 8192)), $saved, $now, $force))
                && @rename($path, $reading);
        } finally {
            fclose($file);
        }
    }

    /**
     * Has the period reached 60 s? It starts at the first line, or earlier, if part of it was already added up.
     *
     * @param Head|null $head without a readable start, the file is damaged: close it now
     * @param array<mixed> $saved
     */
    private function closing(?array $head, array $saved, float $now, bool $force): bool
    {
        if ($force || $head === null) {
            return true;
        }
        $start = is_numeric($saved['start'] ?? null) ? min($head['start'], (float) $saved['start']) : $head['start'];

        return $now - $start >= Metrics::INTERVAL || $head['start'] > $now + Metrics::INTERVAL;
    }

    /**
     * Adds up the lines of a file taken away, delivers the points if the period is over, writes the state and only
     * then deletes the file. `false` if it was left for next time.
     *
     * @param resource $state
     * @param array<mixed> $saved the state, which leaves here up to date
     * @param \Closure(Period): bool $deliver
     */
    private function read(string $reading, $state, array &$saved, float $now, bool $force, \Closure $deliver): bool
    {
        $lines = explode("\n", (string) @file_get_contents($reading));
        $head = self::parseHeader($lines[0]);
        if ($head !== null) {
            unset($lines[0]);
            if ($head['id'] !== '' && $head['id'] === ($saved['done'] ?? null)) {
                // already added up and delivered: only the delete was missing
                return @unlink($reading);
            }
        }
        $closing = $this->closing($head, $saved, $now, $force);
        $metrics = new Metrics($this->warn, $now);
        $metrics->import($saved);
        $first = is_numeric($saved['start'] ?? null) ? (float) $saved['start'] : null;
        $last = is_numeric($saved['last'] ?? null) ? (float) $saved['last'] : 0.0;
        $broken = $head === null ? 1 : 0;
        foreach ($lines as $line) {
            $row = $line === '' ? null : json_decode($line, true);
            if (!is_array($row) || !is_numeric($row['at'] ?? null) || !is_array($row['calls'] ?? null)) {
                $broken += $line === '' ? 0 : 1;
                continue;
            }
            $at = min((float) $row['at'], $now);
            $first ??= $head['start'] ?? $at;
            $last = max($last, $at);
            foreach ($row['calls'] as $raw) {
                $call = Metrics::restore($raw);
                if ($call !== null) {
                    $metrics->add($call);
                }
            }
        }
        if ($broken > 0) {
            ($this->warn)('metrics:broken', 'the metrics file had ' . $broken . ' line(s) that could not be read: the rest was added up.');
        }
        if ($closing) {
            $points = $metrics->drain($now);
            $start = $first ?? $now;
            // the time is that of the last call: with no requests, the period is only closed much later
            $period = ['points' => $points, 'start' => $start, 'end' => max($start, $last), 'resource' => $head['resource'] ?? $this->resource];
            if ($points !== [] && !$deliver($period)) {
                return false;
            }
            $first = null;
            $last = 0.0;
        }
        $saved = ['start' => $first, 'last' => $last, 'done' => $head['id'] ?? null] + $metrics->export();
        $text = Errors::json($saved);
        rewind($state);
        ftruncate($state, 0);
        fwrite($state, $text);
        fflush($state);

        return @unlink($reading);
    }

    /**
     * When the open period started, if part of it was already added up: it is at the beginning of the state, and
     * only whoever creates the file reads it.
     */
    private function openStart(): ?float
    {
        $begin = (string) @file_get_contents(substr($this->path, 0, -strlen('.sum')) . '.state', false, null, 0, 64);

        return preg_match('/^\{"start":(\d+(?:\.\d+)?)[,}]/', $begin, $m) === 1 ? (float) $m[1] : null;
    }

    /** @param array<string, string> $resource */
    private function header(float $start, array $resource): string
    {
        return Errors::json(['start' => $start, 'id' => bin2hex(random_bytes(6)), 'resource' => (object) $resource]) . "\n";
    }

    /** @return Head|null */
    private static function parseHeader(string|false $line): ?array
    {
        $head = is_string($line) ? json_decode($line, true) : null;
        if (!is_array($head) || (!is_float($head['start'] ?? null) && !is_int($head['start'] ?? null)) || !is_array($head['resource'] ?? null)) {
            return null;
        }

        return ['start' => (float) $head['start'], 'id' => is_string($head['id'] ?? null) ? $head['id'] : '', 'resource' => array_filter($head['resource'], 'is_string')];
    }
}
