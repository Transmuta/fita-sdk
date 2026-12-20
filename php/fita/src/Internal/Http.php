<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The SDK's HTTP, with only what ships with PHP.
 *
 * Through curl, when it exists, with TLS verified (certificate and name), a timeout, and without following
 * redirects: its timeout covers the whole request, including resolving the address and a response that
 * trickles in. Without curl, through the native streams (`fopen` with the `http` context), with the same
 * verification, which need the `openssl` extension for HTTPS. With neither, only the local machine over
 * HTTP.
 *
 * The key arrives in the headers as a `SensitiveParameterValue`, which does not show up in a dump or in an
 * error's backtrace, and only becomes text inside the request.
 *
 * Neither path throws: whatever goes wrong becomes `status: 0` (network failure).
 *
 * Several requests at once (`requestMany`, the queues at the end of the request) go out in parallel through
 * `curl_multi` when curl exists, under the same rules; without it, one after another.
 *
 * @internal
 *
 * @phpstan-type Headers array<string, string|\SensitiveParameterValue>
 * @phpstan-type Answer array{status: int, headers: array<string, string>, body: string}
 */
class Http
{
    /** The answer of whoever did not answer: network failure, or the timeout. */
    private const FAILED = ['status' => 0, 'headers' => [], 'body' => ''];

    /** @var 'stream'|'curl'|null */
    private ?string $via;

    /** The timeout for the connection to open, in seconds: finding out that Fita is down does not take the whole one. */
    public float $connectTimeout = 1.0;

    /**
     * @param 'stream'|'curl'|null $via forces a path (in tests); without it, the best one available
     */
    public function __construct(?string $via = null)
    {
        $this->via = $via;
    }

    /** Is it possible to send to this address? */
    public function canReach(string $url): bool
    {
        return $this->pick($url) !== null;
    }

    /** Do the requests of `requestMany` go out in parallel (curl exists, and the path was not forced to streams)? */
    public function parallel(): bool
    {
        return $this->via !== 'stream' && function_exists('curl_multi_init') && function_exists('curl_init');
    }

    /** @return 'stream'|'curl'|null */
    private function pick(string $url): ?string
    {
        if ($this->via !== null) {
            return $this->via;
        }
        if (function_exists('curl_init')) {
            return 'curl';
        }

        return !str_starts_with($url, 'https:') || extension_loaded('openssl') ? 'stream' : null;
    }

    /** The header as text. */
    protected static function reveal(string|\SensitiveParameterValue $value): string
    {
        return $value instanceof \SensitiveParameterValue ? (string) $value->getValue() : $value;
    }

    /**
     * The request headers, one per line.
     *
     * @param Headers $headers
     * @return list<string>
     */
    private static function lines(array $headers): array
    {
        $lines = [];
        foreach ($headers as $name => $value) {
            $lines[] = $name . ': ' . self::reveal($value);
        }

        return $lines;
    }

    /**
     * Reads a line from the start of the response. The status line returns the status, and starts the headers
     * over: if more than one block comes (the `100 Continue`), the last one counts.
     *
     * @param array<string, string> $headers
     */
    private static function header(string $line, array &$headers): ?int
    {
        if (preg_match('#^HTTP/\S+\s+(\d{3})#', $line, $m) === 1) {
            $headers = [];

            return (int) $m[1];
        }
        $colon = strpos($line, ':');
        if ($colon !== false) {
            $headers[strtolower(trim(substr($line, 0, $colon)))] = trim(substr($line, $colon + 1));
        }

        return null;
    }

    /**
     * An HTTP request. Returns `['status' => int, 'headers' => array<string, string>, 'body' => string]`;
     * `status` 0 is a network failure (or a timeout).
     *
     * @param non-empty-string $method
     * @param non-empty-string $url
     * @param Headers $headers names in lowercase
     * @return Answer
     */
    public function request(string $method, string $url, array $headers, ?string $body, float $timeout, int $maxBody = 1048576): array
    {
        try {
            $timeout = max(0.1, $timeout);

            return match ($this->pick($url)) {
                'stream' => $this->viaStream($method, $url, $headers, $body, $timeout, $maxBody),
                'curl' => $this->viaCurl($method, $url, $headers, $body, $timeout, $maxBody),
                default => self::FAILED,
            };
        } catch (\Throwable) {
            return self::FAILED;
        }
    }

    /**
     * Several requests with the same timeout: in parallel through `curl_multi` (see `parallel`), or one after
     * another. Returns the answer of each one, under the same key.
     *
     * @template K of array-key
     * @param array<K, array{method: non-empty-string, url: non-empty-string, headers: Headers, body: ?string}> $requests
     * @return array<K, Answer>
     */
    public function requestMany(array $requests, float $timeout, int $maxBody = 1048576): array
    {
        if (!$this->parallel() || $requests === []) {
            $out = [];
            foreach ($requests as $key => $r) {
                $out[$key] = $this->request($r['method'], $r['url'], $r['headers'], $r['body'], $timeout, $maxBody);
            }

            return $out;
        }
        try {
            return $this->viaCurlMulti($requests, max(0.1, $timeout), $maxBody);
        } catch (\Throwable) {
            return array_map(static fn (): array => self::FAILED, $requests);
        }
    }

    /**
     * @param non-empty-string $method
     * @param non-empty-string $url
     * @param Headers $headers
     * @return Answer
     */
    private function viaStream(string $method, string $url, array $headers, ?string $body, float $timeout, int $maxBody): array
    {
        $lines = self::lines($headers);
        $lines[] = 'connection: close';
        $http = [
            'method' => $method,
            'header' => implode("\r\n", $lines),
            'timeout' => $timeout,
            'follow_location' => 0,
            'max_redirects' => 0,
            'ignore_errors' => true,
            'protocol_version' => 1.1,
        ];
        if ($body !== null) {
            $http['content'] = $body;
        }
        $context = stream_context_create([
            'http' => $http,
            'ssl' => [
                'verify_peer' => true,
                'verify_peer_name' => true,
                'allow_self_signed' => false,
                'SNI_enabled' => true,
            ],
        ]);
        $deadline = microtime(true) + $timeout;
        $handle = @fopen($url, 'rb', false, $context);
        if ($handle === false) {
            return self::FAILED;
        }
        try {
            $meta = stream_get_meta_data($handle);
            $status = 0;
            $response = [];
            foreach (is_array($meta['wrapper_data'] ?? null) ? $meta['wrapper_data'] : [] as $line) {
                $status = is_string($line) ? self::header($line, $response) ?? $status : $status;
            }

            return ['status' => $status, 'headers' => $response, 'body' => self::body($handle, $deadline, $maxBody)];
        } finally {
            fclose($handle);
        }
    }

    /**
     * The body, up to the cap or the deadline. The context's `timeout` applies to each read, not to the request:
     * that is why each one waits only for the time that is left.
     *
     * @param resource $handle
     */
    private static function body($handle, float $deadline, int $maxBody): string
    {
        $read = '';
        while (!feof($handle) && ($room = $maxBody - strlen($read)) > 0) {
            $left = $deadline - microtime(true);
            if ($left <= 0) {
                break;
            }
            stream_set_timeout($handle, (int) $left, (int) (($left - floor($left)) * 1e6));
            $chunk = fread($handle, min(65536, $room));
            if ($chunk === false || ($chunk === '' && stream_get_meta_data($handle)['timed_out'])) {
                break;
            }
            $read .= $chunk;
        }

        return $read;
    }

    /**
     * @param non-empty-string $method
     * @param non-empty-string $url
     * @param Headers $headers
     * @return Answer
     */
    private function viaCurl(string $method, string $url, array $headers, ?string $body, float $timeout, int $maxBody): array
    {
        $box = new \stdClass();
        $ch = $this->curlHandle($method, $url, $headers, $body, $timeout, $maxBody, $box);
        if ($ch === null) {
            return self::FAILED;
        }
        curl_exec($ch);
        $result = self::curlResult($ch, curl_errno($ch), $box);
        if (PHP_VERSION_ID < 80500) {
            curl_close($ch);
        }

        return $result;
    }

    /**
     * @param array<array-key, array{method: non-empty-string, url: non-empty-string, headers: Headers, body: ?string}> $requests
     * @return array<array-key, Answer>
     */
    private function viaCurlMulti(array $requests, float $timeout, int $maxBody): array
    {
        $multi = curl_multi_init();
        $handles = [];
        $boxes = [];
        $codes = [];
        foreach ($requests as $key => $r) {
            $boxes[$key] = new \stdClass();
            $ch = $this->curlHandle($r['method'], $r['url'], $r['headers'], $r['body'], $timeout, $maxBody, $boxes[$key]);
            if ($ch !== null && curl_multi_add_handle($multi, $ch) === CURLM_OK) {
                $handles[$key] = $ch;
            }
        }
        try {
            // curl has each request's timeout; this one only makes sure the loop ends
            $deadline = microtime(true) + $timeout + 1.0;
            do {
                $status = curl_multi_exec($multi, $running);
                while (($info = curl_multi_info_read($multi)) !== false) {
                    $codes[spl_object_id($info['handle'])] = $info['result'];
                }
                if ($running > 0 && curl_multi_select($multi, 0.05) === -1) {
                    usleep(1000);
                }
            } while ($running > 0 && $status === CURLM_OK && microtime(true) < $deadline);
            $out = [];
            foreach ($requests as $key => $r) {
                $ch = $handles[$key] ?? null;
                $code = $ch !== null ? ($codes[spl_object_id($ch)] ?? null) : null;
                // without the result, the request did not finish: it is a network failure
                $out[$key] = $code === null
                    ? self::FAILED
                    : self::curlResult($ch, $code, $boxes[$key]);
            }

            return $out;
        } finally {
            foreach ($handles as $ch) {
                curl_multi_remove_handle($multi, $ch);
                if (PHP_VERSION_ID < 80500) {
                    curl_close($ch);
                }
            }
            curl_multi_close($multi);
        }
    }

    /** @return Answer */
    private static function curlResult(\CurlHandle $ch, int $errno, \stdClass $box): array
    {
        $status = (int) curl_getinfo($ch, CURLINFO_RESPONSE_CODE);
        $failed = $errno !== 0 && $errno !== CURLE_WRITE_ERROR;

        return $failed && $status === 0
            ? self::FAILED
            : ['status' => $status, 'headers' => $box->headers ?? [], 'body' => $box->body ?? ''];
    }

    /**
     * A curl request, with TLS verified, the timeout and without following redirects. What arrives (the headers
     * and the body, up to `$maxBody`) goes into `$box`.
     *
     * @param non-empty-string $method
     * @param non-empty-string $url
     * @param Headers $headers
     */
    private function curlHandle(string $method, string $url, array $headers, ?string $body, float $timeout, int $maxBody, \stdClass $box): ?\CurlHandle
    {
        $ch = curl_init();
        if ($ch === false) {
            return null;
        }
        $lines = self::lines($headers);
        $lines[] = 'expect:';
        $box->headers = [];
        $box->body = '';
        $ms = (int) ceil($timeout * 1000);
        $options = [
            CURLOPT_URL => $url,
            CURLOPT_CUSTOMREQUEST => $method,
            CURLOPT_HTTPHEADER => $lines,
            CURLOPT_FOLLOWLOCATION => false,
            CURLOPT_SSL_VERIFYPEER => true,
            CURLOPT_SSL_VERIFYHOST => 2,
            CURLOPT_TIMEOUT_MS => $ms,
            CURLOPT_CONNECTTIMEOUT_MS => min($ms, max(100, (int) ceil($this->connectTimeout * 1000))),
            CURLOPT_NOSIGNAL => true,
            CURLOPT_PROTOCOLS => CURLPROTO_HTTP | CURLPROTO_HTTPS,
            CURLOPT_HEADERFUNCTION => static function ($ch, string $line) use ($box): int {
                self::header($line, $box->headers);

                return strlen($line);
            },
            CURLOPT_WRITEFUNCTION => static function ($ch, string $chunk) use ($box, $maxBody): int {
                if (strlen($box->body) >= $maxBody) {
                    return 0;
                }
                $box->body .= substr($chunk, 0, $maxBody - strlen($box->body));

                return strlen($chunk);
            },
        ];
        if ($body !== null) {
            $options[CURLOPT_POSTFIELDS] = $body;
        }
        curl_setopt_array($ch, $options);

        return $ch;
    }
}
