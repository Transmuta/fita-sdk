<?php

declare(strict_types=1);

namespace FitaSh\Tests\Support;

use FitaSh\Internal\Http;

/** A fake HTTP: keeps each request and answers what the test told it to. */
final class FakeHttp extends Http
{
    /** @var list<array{method: string, url: string, headers: array<string, string>, body: ?string, timeout: float}> */
    public array $requests = [];

    /** @var array<string, list<array{status: int, headers?: array<string, string>, body?: string}>> by path, in order */
    public array $plan = [];

    public bool $reachable = true;

    /** Sends in parallel, as with curl; without it, one request after another. */
    public bool $parallel = false;

    /** @var list<list<string>> the paths of each parallel round */
    public array $rounds = [];

    /** @var (\Closure(string, string): void)|null */
    public ?\Closure $onRequest = null;

    public function canReach(string $url): bool
    {
        return $this->reachable;
    }

    public function parallel(): bool
    {
        return $this->parallel;
    }

    public function requestMany(array $requests, float $timeout, int $maxBody = 1048576): array
    {
        $this->rounds[] = array_map(static fn (array $r): string => (string) parse_url($r['url'], PHP_URL_PATH), array_values($requests));
        $out = [];
        foreach ($requests as $i => $r) {
            $out[$i] = $this->request($r['method'], $r['url'], $r['headers'], $r['body'], $timeout, $maxBody);
        }

        return $out;
    }

    public function request(string $method, string $url, array $headers, ?string $body, float $timeout, int $maxBody = 1048576): array
    {
        if (isset($headers['content-encoding']) && $headers['content-encoding'] === 'gzip' && $body !== null) {
            $body = (string) gzdecode($body);
        }
        $this->requests[] = ['method' => $method, 'url' => $url, 'connect' => $this->connectTimeout, 'headers' => $headers, 'body' => $body, 'timeout' => $timeout];
        $path = (string) parse_url($url, PHP_URL_PATH);
        if ($this->onRequest !== null) {
            ($this->onRequest)($method, $path);
        }
        $next = isset($this->plan[$path]) && $this->plan[$path] !== [] ? array_shift($this->plan[$path]) : null;
        if ($next === null) {
            if ($path === '/v1/flags/rules') {
                return ['status' => 200, 'headers' => ['etag' => '"r1"'], 'body' => json_encode(['flags' => [self::flag('new-checkout'), self::flag('internal-limit')]])];
            }

            return ['status' => 202, 'headers' => [], 'body' => '{}'];
        }

        return ['status' => $next['status'], 'headers' => $next['headers'] ?? [], 'body' => $next['body'] ?? ''];
    }

    /** @return array<string, mixed> */
    public static function flag(string $key, bool $on = true): array
    {
        return [
            'key' => $key, 'kind' => 'toggle', 'on' => $on, 'fallback' => 'off', 'rest' => 'off',
            'variants' => [['key' => 'on', 'value' => 'true'], ['key' => 'off', 'value' => 'false']],
            'rules' => [['who' => ['kind' => 'everyone'], 'percent' => 100, 'split' => ['on' => 100]]],
        ];
    }

    /** @return list<array{method: string, url: string, headers: array<string, string>, body: ?string, timeout: float}> the headers as text */
    public function to(string $path): array
    {
        $found = array_values(array_filter($this->requests, static fn (array $r): bool => parse_url($r['url'], PHP_URL_PATH) === $path));

        return array_map(static fn (array $r): array => ['headers' => array_map(self::reveal(...), $r['headers'])] + $r, $found);
    }

    /** @return list<mixed> the items of all the requests to the path (JSON lists) */
    public function items(string $path): array
    {
        $out = [];
        foreach ($this->to($path) as $r) {
            foreach (json_decode((string) $r['body'], true) as $item) {
                $out[] = $item;
            }
        }

        return $out;
    }
}
