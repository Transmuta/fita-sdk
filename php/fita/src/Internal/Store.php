<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * What has to survive from one request to the next: the flag rules (with the ETag), the cohort answers, the
 * exposures already sent, the warnings already given and what was not sent.
 *
 * On PHP-FPM and mod_php each request starts from scratch, without the previous one's memory. Without this, the
 * SDK would fetch the rules on every request, send the exposure again on every page and repeat the same warning in
 * the log on every visit. So, like LaunchDarkly's SDK for PHP, what is kept between requests lives in APCu, when it
 * is enabled, or in files in a directory that belongs only to the process's user.
 *
 * The directory (by default `fita-sh-<uid>` inside `sys_get_temp_dir()`) is created with permission 0700, and is
 * only used if it is a real directory (not a link), owned by the same user as the process, with no access for anyone
 * else: on a shared server, another user cannot read the flag rules or plant a file for the SDK to read. Each file
 * is written with permission 0600 and swapped in at once (`rename`), so a reader never sees half a file. If the
 * directory cannot be used, the SDK carries on with the request's memory only, and warns once.
 *
 * @internal
 */
final class Store
{
    /** How many times, 2 ms apart, the turn to write the maps is asked for. */
    private const TURN_TRIES = 25;

    private bool $apcu;
    private ?string $dir = null;
    private string $scope;

    /** @var array<string, array<string, float>> the "already done" maps (exposure, warning), by group */
    private array $maps = [];

    /** @var array<string, array<string, float>> what entered each map in this request */
    private array $fresh = [];

    /** @var array<string, array{0: float, 1: array<mixed>}> */
    private array $memory = [];

    /** @var array<string, resource> */
    private array $locks = [];

    /** Why the directory cannot be used, if it cannot. */
    public ?string $problem = null;

    /**
     * @param string $scope separates the projects and environments that share a machine
     * @param string|false|null $dir the directory; `false` turns files off; `null` uses the default
     */
    public function __construct(#[\SensitiveParameter] string $scope, string|false|null $dir = null, ?bool $apcu = null)
    {
        $this->scope = substr(hash('sha256', $scope), 0, 16);
        $this->apcu = $apcu ?? (function_exists('apcu_enabled') && apcu_enabled());
        if ($dir !== false) {
            $this->dir = $this->prepare($dir ?? self::defaultDir());
        }
    }

    private static function defaultDir(): string
    {
        $user = function_exists('posix_geteuid') ? (string) posix_geteuid() : preg_replace('/[^A-Za-z0-9_-]/', '', get_current_user());

        return rtrim(sys_get_temp_dir(), '/\\') . DIRECTORY_SEPARATOR . 'fita-sh-' . $user;
    }

    /** The directory for the files, if it can be used. */
    public function dir(): ?string
    {
        return $this->dir;
    }

    /** Is APCu what keeps things between requests? */
    public function usesApcu(): bool
    {
        return $this->apcu;
    }

    /** Creates the directory, if missing, and checks that it belongs only to this user. */
    private function prepare(string $dir): ?string
    {
        if (!is_dir($dir)) {
            $old = umask(0077);
            try {
                @mkdir($dir, 0700, true);
            } finally {
                umask($old);
            }
        }
        clearstatcache(true, $dir);
        if (!is_dir($dir) || is_link($dir)) {
            $this->problem = 'the SDK directory is not a directory';

            return null;
        }
        $perms = @fileperms($dir);
        if ($perms === false || ($perms & 0077) !== 0) {
            $this->problem = 'the SDK directory lets other users read it (it needs permission 0700)';

            return null;
        }
        $owner = @fileowner($dir);
        if (function_exists('posix_geteuid')) {
            $mine = posix_geteuid();
        } else {
            // without the posix extension: the owner of a file the process itself has just created
            $probe = @tempnam($dir, '.owner');
            $mine = $probe !== false ? @fileowner($probe) : false;
            if ($probe !== false) {
                @unlink($probe);
            }
        }
        if ($owner === false || $mine === false || $owner !== $mine) {
            $this->problem = 'the SDK directory belongs to another user';

            return null;
        }
        if (!is_writable($dir)) {
            $this->problem = 'the SDK directory is not writable';

            return null;
        }

        return $dir;
    }

    private function path(string $name): ?string
    {
        return $this->dir === null ? null : $this->dir . DIRECTORY_SEPARATOR . $name . '-' . $this->scope . '.json';
    }

    /**
     * What was stored under this name, or `null` if there is nothing, it expired or it cannot be read.
     *
     * @return array<mixed>|null
     */
    public function read(string $name): ?array
    {
        if ($this->apcu) {
            $value = apcu_fetch('fita:' . $this->scope . ':' . $name, $ok);

            return $ok && is_array($value) ? $value : null;
        }
        $path = $this->path($name);
        if ($path === null) {
            $hit = $this->memory[$name] ?? null;

            return $hit !== null && $hit[0] > microtime(true) ? $hit[1] : null;
        }
        $raw = is_file($path) ? @file_get_contents($path) : false;
        if ($raw === false) {
            return null;
        }
        $value = json_decode($raw, true);
        if (!is_array($value) || !is_float($value['until'] ?? null) && !is_int($value['until'] ?? null)) {
            return null;
        }

        return $value['until'] > microtime(true) && is_array($value['data'] ?? null) ? $value['data'] : null;
    }

    /**
     * Stores for `$ttl` seconds.
     *
     * @param array<mixed> $value
     */
    public function write(string $name, array $value, int $ttl): void
    {
        if ($this->apcu) {
            apcu_store('fita:' . $this->scope . ':' . $name, $value, $ttl);

            return;
        }
        $path = $this->path($name);
        if ($path === null) {
            $this->memory[$name] = [microtime(true) + $ttl, $value];

            return;
        }
        self::atomicWrite($path, Errors::json(['until' => microtime(true) + $ttl, 'data' => $value]));
    }

    /** Writes the whole file at once: to a new file (0600) and then the `rename`. */
    public static function atomicWrite(string $path, string $content): bool
    {
        $dir = dirname($path);
        $tmp = @tempnam($dir, '.tmp');
        if ($tmp === false) {
            return false;
        }
        @chmod($tmp, 0600);
        if (@file_put_contents($tmp, $content) !== strlen($content) || !@rename($tmp, $path)) {
            @unlink($tmp);

            return false;
        }

        return true;
    }

    /**
     * Is this the first time for `$key` in `$ttl` seconds? Marks it, and answers `true` only the first time. The group
     * is what comes before the `:` (`exp:…`, `warn:…`).
     */
    public function once(string $key, int $ttl): bool
    {
        if ($this->apcu) {
            return apcu_add('fita:' . $this->scope . ':' . $key, 1, $ttl);
        }
        $group = strstr($key, ':', true) ?: 'general';
        $now = microtime(true);
        if (!isset($this->maps[$group])) {
            $this->maps[$group] = $this->loadMap($group);
        }
        $until = $this->maps[$group][$key] ?? 0.0;
        if ($until > $now) {
            return false;
        }
        $this->maps[$group][$key] = $now + $ttl;
        $this->fresh[$group][$key] = $now + $ttl;

        return true;
    }

    /** @return array<string, float> */
    private function loadMap(string $group): array
    {
        $data = $this->read('map-' . $group);
        $now = microtime(true);
        $out = [];
        foreach (is_array($data) ? $data : [] as $k => $until) {
            if (is_string($k) && (is_float($until) || is_int($until)) && $until > $now) {
                $out[$k] = (float) $until;
            }
        }

        return $out;
    }

    /**
     * Writes the maps that changed, merging them with what another request wrote in the meantime, one request at a time.
     * The wait for the turn is short: past it, a mark may be lost, and the cost is sending a repeated exposure, which
     * Fita already counts only once.
     */
    public function persist(): void
    {
        if ($this->apcu || $this->fresh === []) {
            return;
        }
        for ($i = 0; $i < self::TURN_TRIES && !($turn = $this->lock('maps')); $i++) {
            usleep(2000);
        }
        foreach ($this->fresh as $group => $entries) {
            $map = array_merge($this->loadMap($group), $entries);
            if (count($map) > 10000) {
                asort($map);
                $map = array_slice($map, -10000, null, true);
            }
            $longest = $map === [] ? 60 : (int) ceil(max($map) - microtime(true)) + 1;
            $this->write('map-' . $group, $map, max(60, $longest));
        }
        $this->fresh = [];
        if ($turn ?? false) {
            $this->unlock('maps');
        }
    }

    /** Takes the turn to do `$name` (fetching the rules, for example), without waiting. */
    public function lock(string $name, int $ttl = 15): bool
    {
        if ($this->apcu) {
            return apcu_add('fita:' . $this->scope . ':lock:' . $name, getmypid(), $ttl);
        }
        if ($this->dir === null) {
            return true;
        }
        $handle = @fopen($this->dir . DIRECTORY_SEPARATOR . $name . '-' . $this->scope . '.lock', 'c');
        if ($handle === false) {
            return true;
        }
        if (!flock($handle, LOCK_EX | LOCK_NB)) {
            fclose($handle);

            return false;
        }
        $this->locks[$name] = $handle;

        return true;
    }

    /** Gives the turn back. */
    public function unlock(string $name): void
    {
        if ($this->apcu) {
            apcu_delete('fita:' . $this->scope . ':lock:' . $name);

            return;
        }
        if (isset($this->locks[$name])) {
            flock($this->locks[$name], LOCK_UN);
            fclose($this->locks[$name]);
            unset($this->locks[$name]);
        }
    }

    /** The project's short name on this machine, for the files of the stored queue. */
    public function scope(): string
    {
        return $this->scope;
    }
}
