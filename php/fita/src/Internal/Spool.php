<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The queue on disk, which keeps the site independent of Fita: each request only appends what it has to a file,
 * and **one at a time** sends for all of them.
 *
 * PHP-FPM has no background thread: sending is done by a process that serves pages. If each request sent its own,
 * Fita's delay would be the site's, and with Fita down the site would stop too, with every process waiting. With
 * the send lock (`lock`), at most one process waits, and the others write and leave. After a failure, nobody tries
 * again until the scheduled time (1 s, 2 s, 4 s… up to 5 min, or the `Retry-After`): until then, not even the one
 * that would get the lock touches the network.
 *
 * In the SDK's directory (permission 0600, already redacted, as it would go over the network), per queue (logs,
 * errors, events, traces and metrics):
 *
 * - `queue-…-logs.items`: one item per line, appended with the file's lock (`flock`);
 * - `queue-…-logs-<time>-….items`: the same, already full, waiting its turn;
 * - `….sending.<pid>`: what the request holding the send lock took. If it dies halfway, the next one to get the
 *   lock sends it again.
 *
 * The cap is the queue's own (10 MB): when full, the oldest logs and traces go first, then events and metrics, and
 * errors last. A damaged line (a process killed in the middle of the write) is skipped. Nobody waits for a file's
 * lock longer than 200 ms.
 *
 * Without the directory (or if it was refused), there is no queue on disk: `Flusher` sends from memory, with a short
 * timeout.
 *
 * @internal
 */
final class Spool
{
    private const PRIORITY = ['logs' => 0, 'traces' => 0, 'events' => 1, 'metrics' => 1, 'errors' => 2];
    private const STATE = 'queue-state';
    private const LOCK_WAIT = 0.2;

    private readonly int $segment;

    /** @var resource|null */
    private $sending = null;

    /** @var array<string, array{backoff: float, next: float, silent: bool}>|null `silent`: nobody answered */
    private ?array $gate = null;

    public function __construct(private readonly Store $store, private readonly int $maxBytes)
    {
        // the cap holds even with a half-full open file in every queue
        $this->segment = max(1024, min(1024 * 1024, intdiv($maxBytes, 20)));
    }

    /** Is there a directory to store in? */
    public function available(): bool
    {
        return $this->store->dir() !== null;
    }

    private function prefix(): string
    {
        return (string) $this->store->dir() . DIRECTORY_SEPARATOR . 'queue-' . $this->store->scope() . '-';
    }

    // ----- the backoff after a failure -----

    /** @return array<string, array{backoff: float, next: float, silent: bool}> */
    private function gate(): array
    {
        if ($this->gate === null) {
            $this->gate = [];
            foreach ($this->store->read(self::STATE) ?? [] as $lane => $s) {
                if (is_string($lane) && is_array($s) && is_numeric($s['backoff'] ?? null) && is_numeric($s['next'] ?? null)) {
                    $this->gate[$lane] = ['backoff' => (float) $s['backoff'], 'next' => (float) $s['next'], 'silent' => ($s['silent'] ?? false) === true];
                }
            }
        }

        return $this->gate;
    }

    /** Another request may have changed the backoff: read it again on the next question. */
    public function refresh(): void
    {
        $this->gate = null;
    }

    /**
     * The queues that may touch the network now.
     *
     * @return list<string>
     */
    public function open(float $now): array
    {
        $gate = $this->gate();

        return array_values(array_filter(array_keys(self::PRIORITY), static fn (string $lane): bool => ($gate[$lane]['next'] ?? 0.0) <= $now));
    }

    /** Until when the queue waits (0 without a wait). */
    public function wakeAt(string $lane): float
    {
        return $this->gate()[$lane]['next'] ?? 0.0;
    }

    /** When the first queue with something to send can try again, or `null` if there is nothing to send. */
    public function wake(): ?float
    {
        $at = null;
        foreach ($this->files() as $file) {
            if ($file['size'] > 0) {
                $next = $this->gate()[$file['lane']]['next'] ?? 0.0;
                $at = $at === null ? $next : min($at, $next);
            }
        }

        return $at;
    }

    /** The last attempt failed: the next one is a probe, with a short timeout. */
    public function failing(): bool
    {
        foreach ($this->gate() as $s) {
            if ($s['backoff'] > 0) {
                return true;
            }
        }

        return false;
    }

    /**
     * How many requests may go now, one queue at a time (`$lane`) or in all: after a failure, a single one finds out
     * whether Fita is back. It holds for every queue when nobody answered, and only for its own when Fita did.
     */
    public function room(?string $lane, int $most): int
    {
        $waits = $lane === null
            ? array_filter($this->gate(), static fn (array $s): bool => $s['silent'] && $s['backoff'] > 0)
            : ($this->gate()[$lane]['backoff'] ?? 0) > 0;

        return $waits ? 1 : $most;
    }

    /**
     * The send did not go out: schedules the next attempt. With no answer at all (`$lane` null), it holds for every
     * queue, because it is Fita that is not answering; with an answer (a 429), only for its own.
     */
    public function failed(?string $lane, ?float $retryAfter, float $now): void
    {
        $this->refresh();
        $gate = $this->gate();
        foreach ($lane === null ? array_keys(self::PRIORITY) : [$lane] as $name) {
            $backoff = Lane::nextBackoff($gate[$name]['backoff'] ?? 0.0);
            $gate[$name] = ['backoff' => $backoff, 'next' => $now + ($retryAfter ?? $backoff), 'silent' => $lane === null];
        }
        $this->gate = $gate;
        $this->store->write(self::STATE, $gate, 3600);
    }

    /** Fita answered: no backoff for this queue, or for the ones that were only waiting because it was silent. */
    public function succeeded(string $lane): void
    {
        $before = $this->gate();
        $gate = array_filter($before, static fn (array $s, string $name): bool => $name !== $lane && !$s['silent'], ARRAY_FILTER_USE_BOTH);
        if ($gate !== $before) {
            $this->gate = $gate;
            $this->store->write(self::STATE, $gate, 3600);
        }
    }

    // ----- the send lock -----

    /** Takes the turn to send, without waiting: if another process is sending, it sends this one's data too. */
    public function lock(): bool
    {
        if (!$this->available()) {
            return true;
        }
        $handle = @fopen($this->prefix() . 'send.lock', 'c');
        if ($handle === false) {
            return false;
        }
        if (!flock($handle, LOCK_EX | LOCK_NB)) {
            fclose($handle);

            return false;
        }
        $this->sending = $handle;

        return true;
    }

    /** Gives the turn back (closing the file releases the lock). */
    public function unlock(): void
    {
        if ($this->sending !== null) {
            fclose($this->sending);
            $this->sending = null;
        }
    }

    // ----- what comes in -----

    /**
     * Appends the items of a queue. Returns how many items were lost (a full disk, the cap).
     *
     * @param list<string> $items each one already in JSON (or the error's envelope)
     */
    public function append(string $lane, array $items): int
    {
        if ($items === []) {
            return 0;
        }
        if (!$this->available() || !isset(self::PRIORITY[$lane])) {
            return count($items);
        }
        $text = self::lines($items);
        $path = $this->prefix() . $lane . '.items';
        $file = self::openLocked($path);
        if ($file === null) {
            return count($items);
        }
        try {
            $size = self::size($file);
            if ($size === 0) {
                @chmod($path, 0600);
            } else {
                fseek($file, -1, SEEK_END);
                // the half-written line of a process that died does not take the current ones with it
                $text = (fgetc($file) === "\n" ? '' : "\n") . $text;
            }
            @fseek($file, 0, SEEK_END);
            if (@fwrite($file, $text) !== strlen($text) || !@fflush($file)) {
                @ftruncate($file, $size);

                return count($items);
            }
            if ($size + strlen($text) < $this->segment) {
                return 0;
            }
            @rename($path, $this->closedName($lane));
        } finally {
            fclose($file);
        }

        return $this->shed();
    }

    /**
     * The items as they go to the file, one per line (`item` reads them back).
     *
     * @param list<string> $items
     */
    private static function lines(array $items): string
    {
        $text = '';
        foreach ($items as $item) {
            // the error's envelope has several lines: it goes as a text in JSON, on a single one
            $text .= (str_contains($item, "\n") ? Errors::json($item) : $item) . "\n";
        }

        return $text;
    }

    /**
     * The size of an open file, without what PHP keeps from an earlier question.
     *
     * @param resource $file
     * @return int<0, max>
     */
    public static function size($file): int
    {
        return max(0, (int) (fstat($file)['size'] ?? 0));
    }

    /**
     * Opens the file with the lock. Whoever sends takes it away with a `rename`, and whoever was waiting for the lock
     * ends up holding the wrong file: then it opens again.
     *
     * @return resource|null
     */
    public static function openLocked(string $path)
    {
        $deadline = microtime(true) + self::LOCK_WAIT;
        do {
            $file = @fopen($path, 'c+b');
            if ($file === false) {
                return null;
            }
            while (!flock($file, LOCK_EX | LOCK_NB)) {
                if (microtime(true) >= $deadline) {
                    fclose($file);

                    return null;
                }
                usleep(random_int(50, 500));
            }
            clearstatcache(true, $path);
            $same = @stat($path);
            // PHP keeps this size, and on 8.2 the write does not clear it: whoever asked afterwards would read an
            // empty file, and what the request has just written would only go out in a later one
            clearstatcache(true, $path);
            if ($same !== false && $same['ino'] === (fstat($file)['ino'] ?? null)) {
                return $file;
            }
            fclose($file);
        } while (microtime(true) < $deadline);

        return null;
    }

    private function closedName(string $lane): string
    {
        return $this->prefix() . $lane . sprintf('-%014.3f-%s.items', microtime(true), bin2hex(random_bytes(4)));
    }

    /** @return list<array{path: string, lane: string, size: int, current: bool, claimed: string}> the oldest first */
    private function files(): array
    {
        $out = [];
        foreach (glob($this->prefix() . '*.items*') ?: [] as $path) {
            if (preg_match('/-(logs|traces|events|metrics|errors)(-[\d.]+-[0-9a-f]+)?\.items(\.sending\.\d+)?$/', $path, $m) === 1) {
                $out[] = ['path' => $path, 'lane' => $m[1], 'size' => (int) @filesize($path), 'current' => ($m[2] ?? '') === '', 'claimed' => $m[3] ?? ''];
            }
        }
        usort($out, static fn (array $a, array $b): int => [$a['current'], $a['path']] <=> [$b['current'], $b['path']]);

        return $out;
    }

    /** The cap: the oldest full file goes, from the least important queue, until it is at 75% of the cap. */
    private function shed(): int
    {
        $files = $this->files();
        $total = array_sum(array_column($files, 'size'));
        $limit = $this->maxBytes * 0.75;
        if ($total <= $limit) {
            return 0;
        }
        $files = array_values(array_filter($files, static fn (array $f): bool => !$f['current'] && $f['claimed'] === ''));
        usort($files, static fn (array $a, array $b): int => [self::PRIORITY[$a['lane']], $a['path']] <=> [self::PRIORITY[$b['lane']], $b['path']]);
        $dropped = 0;
        foreach ($files as $file) {
            if ($total <= $limit) {
                break;
            }
            $lines = substr_count((string) @file_get_contents($file['path']), "\n");
            if (@unlink($file['path'])) {
                $total -= $file['size'];
                $dropped += max(1, $lines);
            }
        }

        return $dropped;
    }

    // ----- what goes out -----

    /**
     * Is there anything to send? With `$lanes`, only in those queues.
     *
     * @param list<string>|null $lanes
     */
    public function waiting(?array $lanes = null): bool
    {
        if (!$this->available()) {
            return false;
        }
        foreach ($this->files() as $file) {
            if ($file['size'] > 0 && ($lanes === null || in_array($file['lane'], $lanes, true))) {
                return true;
            }
        }

        return false;
    }

    /**
     * Takes the oldest files of each queue, up to a full one, with their items. Only whoever holds the send lock calls
     * this: so anything already taken belongs to a process that died, and counts again.
     *
     * @param list<string> $lanes
     * @return array<string, array{files: list<string>, items: list<string>, size: int}>
     */
    public function take(array $lanes): array
    {
        $out = [];
        $full = [];
        foreach ($this->files() as $file) {
            $lane = $file['lane'];
            if ($file['size'] === 0 || isset($full[$lane]) || !in_array($lane, $lanes, true)) {
                continue;
            }
            if (isset($out[$lane]) && $out[$lane]['size'] + $file['size'] > 2 * $this->segment) {
                // the newer ones wait their turn, so that the order is not lost
                $full[$lane] = true;
                continue;
            }
            $base = $file['claimed'] !== '' ? substr($file['path'], 0, -strlen($file['claimed'])) : $file['path'];
            if ($file['current']) {
                // with the file's lock: nobody is in the middle of a line
                $handle = self::openLocked($file['path']);
                if ($handle === null) {
                    continue;
                }
                $base = $this->closedName($lane);
            }
            $claimed = $base . '.sending.' . getmypid();
            $ok = $claimed === $file['path'] || @rename($file['path'], $claimed);
            if (isset($handle)) {
                fclose($handle);
                unset($handle);
            }
            if (!$ok) {
                continue;
            }
            $items = [];
            foreach (explode("\n", (string) @file_get_contents($claimed)) as $line) {
                $item = self::item($line);
                if ($item !== null) {
                    $items[] = $item;
                }
            }
            if ($items === []) {
                @unlink($claimed);
                continue;
            }
            $out[$lane] ??= ['files' => [], 'items' => [], 'size' => 0];
            $out[$lane]['files'][] = $claimed;
            $out[$lane]['size'] += $file['size'];
            array_push($out[$lane]['items'], ...$items);
        }

        return $out;
    }

    /** The item of a line, if it is whole: a broken one in the batch would make Fita reject the others. */
    private static function item(string $line): ?string
    {
        if ($line === '') {
            return null;
        }
        if ($line[0] === '"') {
            $text = json_decode($line);

            return is_string($text) ? $text : null;
        }
        $valid = $line[0] === '{' && (function_exists('json_validate') ? json_validate($line) : json_decode($line) !== null);

        return $valid ? $line : null;
    }

    /**
     * Everything that was in these files went out (or was rejected, and does not come back).
     *
     * @param list<string> $files
     */
    public function done(array $files): void
    {
        foreach ($files as $file) {
            @unlink($file);
        }
    }

    /**
     * What did not go out returns to the queue, where it was.
     *
     * @param list<string> $files
     * @param list<string> $items what is left
     * @param bool $whole nothing went out: giving the files their names back is enough, without writing again
     */
    public function putBack(array $files, array $items, bool $whole): void
    {
        $base = static fn (string $claimed): string => (string) preg_replace('/\.sending\.\d+$/', '', $claimed);
        if (!$whole) {
            // a part went out: one file remains, with what is left
            if (Store::atomicWrite($base($files[0]), self::lines($items))) {
                $this->done($files);

                return;
            }
            // the disk filled up halfway: better to send a few again than to lose them all
        }
        foreach ($files as $file) {
            @rename($file, $base($file));
        }
    }
}
