<?php

declare(strict_types=1);

namespace FitaSh\Internal;

use FitaSh\Client;

/**
 * The SDK's calls to Fita: the address of each one, the key in the header, gzip, the timeout and what the
 * answer means. The caller decides when to send, and what to do with the answer.
 *
 * @internal
 *
 * @phpstan-type Answer array{status: int, headers: array<string, string>, body: string}
 * @phpstan-type Verdict array{ok: bool, retry: bool, after: ?float, status: int, code: string}
 */
final class Api
{
    /** The timeout of a request, if the sender has that much time. */
    public const PATIENCE = 10.0;

    private const PATHS = [
        'logs' => '/v1/logs', 'errors' => '/api/1/envelope/', 'events' => '/v1/events', 'traces' => '/v1/traces', 'metrics' => '/v1/metrics',
    ];

    /** The name of each queue in the warnings. */
    private const NAMES = ['logs' => 'logs', 'errors' => 'errors', 'events' => 'events', 'traces' => 'traces', 'metrics' => 'metrics', 'flags' => 'flags'];

    /** From here up, the body is compressed. */
    private const GZIP_BYTES = 1024;

    /** The most that is read from an answer. */
    private const MAX_ANSWER = 64 * 1024;
    private const MAX_COHORTS = 1024 * 1024;
    private const MAX_RULES = 16 * 1024 * 1024;

    public function __construct(
        private readonly \SensitiveParameterValue $key,
        private readonly string $host,
        private readonly string $env,
        private readonly Http $http,
        private readonly Clock $clock,
        private readonly Alerts $alerts,
    ) {
    }

    /** Do the requests of a `post` go out in parallel? Without curl, they go out one after another. */
    public function parallel(): bool
    {
        return $this->http->parallel();
    }

    /**
     * Sends several ready bodies in parallel, with the same timeout. Returns what happened to each one, under
     * the same key.
     *
     * @param array<int, array{lane: string, body: string, ...}> $jobs
     * @param float $left how much time the sender has left
     * @param bool $testing the last attempt failed (see `connectWithin`)
     * @return array<int, Verdict>
     */
    public function post(array $jobs, float $left, bool $testing): array
    {
        $this->connectWithin($testing);
        $requests = array_map(fn (array $job): array => $this->outgoing($job['lane'], $job['body']), $jobs);
        $answers = Bridge::quiet(fn (): array => $this->http->requestMany($requests, min(self::PATIENCE, $left), self::MAX_ANSWER));

        return array_map($this->judge(...), $answers);
    }

    /**
     * The flag rules for the environment. With the `$etag` of the ones already here, the answer is a 304 if
     * nothing changed.
     *
     * @return Answer
     */
    public function rules(?string $etag, float $timeout, bool $testing): array
    {
        $headers = ['authorization' => $this->bearer(), 'user-agent' => Client::USER_AGENT];
        if ($etag !== null) {
            $headers['if-none-match'] = $etag;
        }
        $url = $this->host . '/v1/flags/rules?env=' . rawurlencode($this->env);
        $this->connectWithin($testing);

        return Bridge::quiet(fn (): array => $this->http->request('GET', $url, $headers, null, $timeout, self::MAX_RULES));
    }

    /**
     * Fita's answer for one user's flags: only Fita knows who is in each cohort.
     *
     * @param array<string, mixed> $context the user
     * @return Answer
     */
    public function flagsOf(array $context, float $timeout, bool $testing): array
    {
        $headers = ['authorization' => $this->bearer(), 'content-type' => 'application/json', 'user-agent' => Client::USER_AGENT];
        $body = Errors::json(['env' => $this->env, 'context' => $context]);
        $this->connectWithin($testing);

        return Bridge::quiet(fn (): array => $this->http->request('POST', $this->host . '/v1/flags', $headers, $body, $timeout, self::MAX_COHORTS));
    }

    /** Warns that Fita rejected what this queue sent (a 4xx or a redirect). */
    public function refused(string $lane, int $status, string $code): void
    {
        $what = self::NAMES[$lane];
        $hint = match (true) {
            $status === 401 => 'the key was rejected; check FITA_KEY',
            $status === 403 => 'rejected (' . $code . '): the plan does not include the product, the workspace is paused or the key cannot be used for this',
            $status >= 300 && $status < 400 => 'the server redirected to another address (' . $status . '), and the SDK does not follow redirects: check FITA_HOST',
            default => 'rejected (' . $status . ' ' . $code . ')',
        };
        $this->alerts->alert('refused:' . $what . ':' . $status, $what . ': ' . $hint . '. What was rejected is not sent again.');
    }

    /**
     * Fita is down: no request in the round got an answer. If one did, Fita is up, and whatever timed out is
     * a matter of that queue alone.
     *
     * @param array<int, Verdict> $verdicts
     */
    public static function nobodyAnswered(array $verdicts): bool
    {
        return array_sum(array_column($verdicts, 'status')) === 0;
    }

    /**
     * How long to wait, in seconds, according to `Retry-After` (a number or a date), up to 5 min. `null` if it
     * is missing or unusable.
     */
    public static function retryAfter(?string $header, float $now): ?float
    {
        $header = trim($header ?? '');
        if ($header === '') {
            return null;
        }
        if (is_numeric($header)) {
            $seconds = (float) $header;
        } else {
            $when = strtotime($header);
            if ($when === false) {
                return null;
            }
            $seconds = $when - $now;
        }

        return is_finite($seconds) && $seconds > 0 ? min($seconds, Lane::MAX_BACKOFF) : null;
    }

    /**
     * After a failure, the next request is a probe: the connection gets less time to open. The answer does not:
     * if Fita stores the data and is slow to answer, it would count the same data again on every attempt.
     */
    private function connectWithin(bool $testing): void
    {
        $this->http->connectTimeout = $testing ? 0.5 : 1.0;
    }

    /**
     * The key, in the header: only `Http` reads it, inside the request. That way it does not show up in a
     * `var_dump` of the client or in the arguments of an error's backtrace.
     */
    private function bearer(): \SensitiveParameterValue
    {
        return new \SensitiveParameterValue('Bearer ' . $this->key->getValue());
    }

    /**
     * The request for a ready body: the queue's address, the key in the header and gzip.
     *
     * @return array{method: non-empty-string, url: non-empty-string, headers: array<string, string|\SensitiveParameterValue>, body: string}
     */
    private function outgoing(string $lane, string $body): array
    {
        $headers = $lane === 'errors'
            ? [
                'content-type' => 'application/x-sentry-envelope',
                'x-sentry-auth' => new \SensitiveParameterValue('Sentry sentry_version=7, sentry_key=' . $this->key->getValue() . ', sentry_client=' . Client::USER_AGENT),
                'user-agent' => Client::USER_AGENT,
            ]
            : [
                'authorization' => $this->bearer(),
                'content-type' => 'application/json',
                'user-agent' => Client::USER_AGENT,
            ];
        if (strlen($body) >= self::GZIP_BYTES && function_exists('gzencode')) {
            $gz = @gzencode($body);
            if (is_string($gz)) {
                $body = $gz;
                $headers['content-encoding'] = 'gzip';
            }
        }

        return ['method' => 'POST', 'url' => $this->host . self::PATHS[$lane], 'headers' => $headers, 'body' => $body];
    }

    /**
     * What the answer means: sent, try again (with the `Retry-After`) or rejected.
     *
     * @param Answer $answer
     * @return Verdict
     */
    private function judge(array $answer): array
    {
        $status = $answer['status'];
        $verdict = ['ok' => false, 'retry' => false, 'after' => null, 'status' => $status, 'code' => ''];
        if ($status >= 200 && $status < 300) {
            return ['ok' => true] + $verdict;
        }
        if ($status === 0 || $status === 408 || $status === 429 || ($status >= 500 && $status !== 501)) {
            return ['retry' => true, 'after' => self::retryAfter($answer['headers']['retry-after'] ?? null, $this->clock->now())] + $verdict;
        }
        if ($status >= 300 && $status < 400) {
            // repeating does not change the destination: warn and discard, like a 4xx
            return ['code' => 'redirect'] + $verdict;
        }

        return ['code' => self::refusalCode($status, $answer['body'])] + $verdict;
    }

    private static function refusalCode(int $status, string $body): string
    {
        $parsed = json_decode(substr($body, 0, 4096), true);
        $code = is_array($parsed) && is_array($parsed['error'] ?? null) ? ($parsed['error']['code'] ?? null) : null;

        return is_string($code) ? Text::cut($code, 64) : 'http_' . $status;
    }
}
