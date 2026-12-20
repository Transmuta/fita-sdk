<?php

declare(strict_types=1);

namespace FitaSh\Tests\Support;

/**
 * Starts the fake ingest (`ingest.php`) in a `php -S`, on a free port, with several processes (parallel requests are
 * served at the same time, as in Fita).
 */
final class Ingest
{
    /** @var resource */
    private $process;
    public readonly string $url;

    /** The file with the requests, one per line. */
    public readonly string $log;
    private string $plan;

    /**
     * @param array<string, list<array<string, mixed>>> $plan
     * @param float $hold how long each POST without a plan waits before answering (Fita only confirms what it has
     *     already stored)
     */
    public function __construct(array $plan = [], float $hold = 0.0)
    {
        $dir = sys_get_temp_dir();
        $this->log = (string) tempnam($dir, 'fita-log');
        $this->plan = (string) tempnam($dir, 'fita-plan');
        file_put_contents($this->plan, json_encode((object) $plan));
        $port = self::freePort();
        $this->url = 'http://127.0.0.1:' . $port;
        $this->process = proc_open(
            [PHP_BINARY, '-n', '-d', 'variables_order=EGPCS', '-S', '127.0.0.1:' . $port, __DIR__ . '/ingest.php'],
            [0 => ['file', '/dev/null', 'r'], 1 => ['file', '/dev/null', 'w'], 2 => ['file', '/dev/null', 'w']],
            $pipes,
            null,
            ['FAKE_LOG' => $this->log, 'FAKE_PLAN' => $this->plan, 'FAKE_HOLD' => (string) $hold, 'PHP_CLI_SERVER_WORKERS' => '8', 'PATH' => (string) getenv('PATH')],
        );
        for ($i = 0; $i < 100; $i++) {
            $s = @fsockopen('127.0.0.1', $port, $errno, $errstr, 0.1);
            if ($s !== false) {
                fclose($s);

                return;
            }
            usleep(50000);
        }
        throw new \RuntimeException('the fake ingest did not start');
    }

    public static function freePort(): int
    {
        $s = stream_socket_server('tcp://127.0.0.1:0');
        $name = stream_socket_get_name($s, false);
        fclose($s);

        return (int) substr((string) $name, strrpos((string) $name, ':') + 1);
    }

    /** @return list<array{method: string, uri: string, path: string, headers: array<string, string>, body: string}> */
    public function requests(?string $path = null): array
    {
        $out = [];
        foreach (file($this->log, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES) ?: [] as $line) {
            $r = json_decode($line, true);
            if ($path === null || $r['path'] === $path) {
                $out[] = $r;
            }
        }

        return $out;
    }

    public function __destruct()
    {
        $status = proc_get_status($this->process);
        if ($status['running']) {
            proc_terminate($this->process);
        }
        proc_close($this->process);
        @unlink($this->log);
        @unlink($this->plan);
    }
}
