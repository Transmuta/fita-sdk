<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * Reads the `Fita::init` options and the environment variables, which win over the code.
 *
 * A wrong option never takes the app down or turns the SDK off: the default is used, with a warning. Only three
 * things keep it off: no usable key, a host that is not safe, or a PHP that does not speak HTTPS.
 *
 * The key arrives inside `$o`: that is why every parameter that carries it has `#[\SensitiveParameter]`, and
 * nothing here keeps `$o` in a property.
 *
 * @internal
 *
 * @phpstan-import-type Batch from Settings
 */
final class SettingsReader
{
    private const OPTIONS = [
        'key', 'service', 'env', 'release', 'host', 'region', 'log_level', 'php_errors',
        'capture_uncaught', 'flush_on_exit', 'finish_request', 'redact', 'before_send', 'enabled',
        'buffer_bytes', 'batch', 'sample_rate', 'flags_interval', 'cache_dir', 'metrics',
    ];

    private const REGIONS = ['br', 'us', 'de'];

    /** The default batch, which is also the cap: 1 s, 500 items or 1 MB, whichever comes first. */
    private const BATCH = ['interval' => 1.0, 'max_items' => 500, 'max_bytes' => 1024 * 1024];

    /** The batch interval is between 0.1 s and 60 s. */
    private const BATCH_INTERVAL = [0.1, 60.0];

    private const BUFFER_BYTES = 10 * 1024 * 1024;
    private const FLAGS_INTERVAL = 30.0;

    /**
     * The package names that do not say which service it is: the framework's skeleton, which every app created from
     * it inherits unchanged.
     */
    private const SKELETONS = [
        '__root__', 'laravel/laravel', 'symfony/skeleton', 'symfony/website-skeleton',
        'slim/slim-skeleton', 'cakephp/app', 'laminas/laminas-mvc-skeleton', 'yiisoft/yii2-app-basic',
    ];

    /** Where each hosting platform and each CI puts the commit that is live. */
    private const RELEASE_VARS = [
        'RENDER_GIT_COMMIT', 'RAILWAY_GIT_COMMIT_SHA', 'HEROKU_SLUG_COMMIT', 'SOURCE_VERSION',
        'VERCEL_GIT_COMMIT_SHA', 'GITHUB_SHA', 'CI_COMMIT_SHA', 'K_REVISION',
    ];

    public function __construct(private readonly Alerts $alerts, private readonly Http $http)
    {
    }

    /**
     * The configuration, or `null` if the SDK does not start (the reason has already been given in a warning).
     *
     * @param array<string, mixed> $o the `Fita::init` options
     */
    public function read(#[\SensitiveParameter] array $o): ?Settings
    {
        $unknown = array_diff(array_keys($o), self::OPTIONS);
        if ($unknown !== []) {
            sort($unknown);
            $this->alerts->alert('init:unknown', 'unknown option in Fita::init, ignored: ' . implode(', ', $unknown));
        }
        $cacheDir = $o['cache_dir'] ?? null;
        $cacheDir = is_string($cacheDir) || $cacheDir === false ? $cacheDir : null;
        if (($o['enabled'] ?? null) === false || strtolower(Env::get('FITA_ENABLED') ?? '') === 'false') {
            return null;
        }
        $key = Keys::parse(Env::get('FITA_KEY') ?? ($o['key'] ?? null));
        if (is_string($key)) {
            return $this->off(new Store('warnings', $cacheDir), 'init:key', $key . ': the SDK is off. Set FITA_KEY to the secret key of the project.');
        }
        $host = Env::get('FITA_HOST') ?? (is_string($o['host'] ?? null) ? $o['host'] : null);
        $host = $host !== null ? Keys::safeHost($host) : Keys::regionHost($key['region']);
        if ($host === null) {
            return $this->off(new Store('warnings', $cacheDir), 'init:host', 'the host must be HTTPS (HTTP only for localhost): the key must not cross the network unencrypted. The SDK is off.');
        }
        $env = Env::get('FITA_ENV') ?? self::filled($o['env'] ?? null) ?? 'production';
        $store = $this->alerts->store = new Store($key['value'] . '|' . $host . '|' . $env, $cacheDir);
        $this->checkRegion(Env::get('FITA_REGION') ?? ($o['region'] ?? null), $key['region']);
        if ($store->problem !== null) {
            $this->alerts->alert('init:cache', $store->problem . ': the SDK carries on without keeping anything between requests (flag rules are fetched again, what is not sent in time is not stored, and metrics from pages are not sent). Use the cache_dir option.');
        }
        if (!$this->http->canReach($host)) {
            return $this->off($store, 'init:http', 'without the openssl or curl extension, PHP does not speak HTTPS: the SDK is off.');
        }
        if ($key['kind'] === 'public') {
            $this->alerts->alert('init:public', 'on the server, use the secret key (fita_…_sec_…): the public one only sends events and reads flags, and logs and errors will be rejected.');
        }
        $hostname = @gethostname();
        $interval = $o['flags_interval'] ?? null;
        $buffer = $o['buffer_bytes'] ?? null;

        // the order of the arguments is the order of the warnings they give
        return new Settings(
            key: new \SensitiveParameterValue($key['value']),
            store: $store,
            host: $host,
            env: $env,
            minLevel: $this->minLevel($o['log_level'] ?? null, $env),
            policy: $this->policy($o['redact'] ?? null),
            release: self::release($o['release'] ?? null),
            service: self::service($o['service'] ?? null),
            sampleRate: $this->sampleRate($o['sample_rate'] ?? null),
            dryRun: $env === 'development',
            beforeSend: is_callable($o['before_send'] ?? null) ? \Closure::fromCallable($o['before_send']) : null,
            flagsInterval: (is_int($interval) || is_float($interval)) && $interval > 0 ? (float) $interval : self::FLAGS_INTERVAL,
            serverName: is_string($hostname) ? $hostname : '',
            finishRequest: ($o['finish_request'] ?? true) !== false,
            phpErrors: ($o['php_errors'] ?? true) !== false,
            captureUncaught: ($o['capture_uncaught'] ?? true) !== false,
            flushOnExit: ($o['flush_on_exit'] ?? true) !== false,
            bufferBytes: is_int($buffer) && $buffer > 0 ? $buffer : self::BUFFER_BYTES,
            batch: $this->batch($o['batch'] ?? null),
            metrics: Metrics::mode($o['metrics'] ?? null, Env::get('FITA_METRICS'), $key['kind'] === 'public', fn (string $m) => $this->alerts->alert('init:metrics', $m)),
        );
    }

    /** The SDK does not start: warns, and remembers the warning so the next request does not repeat it. */
    private function off(#[\SensitiveParameter] Store $store, string $topic, string $message): null
    {
        $this->alerts->store = $store;
        $this->alerts->alert($topic, $message);
        $store->persist();
        $this->alerts->store = null;

        return null;
    }

    private static function filled(mixed $option): ?string
    {
        return is_string($option) && $option !== '' ? $option : null;
    }

    /** The minimum log level: `info` in `production`, `debug` elsewhere. */
    private function minLevel(mixed $option, string $env): int
    {
        $default = $env === 'production' ? 'info' : 'debug';
        $level = strtolower(trim(Env::get('FITA_LOG_LEVEL') ?? self::filled($option) ?? $default));
        if ($level === 'warning') {
            $level = 'warn';
        }
        if (!isset(Settings::LEVELS[$level])) {
            $this->alerts->alert('init:level', 'log_level ' . var_export($level, true) . ' does not exist (debug, info, warn or error): using the default for ' . $env . ', ' . $default . '.');
            $level = $default;
        }

        return Settings::LEVELS[$level];
    }

    private function policy(mixed $option): Redact
    {
        $policy = new Redact($option);
        if ($policy->refused !== []) {
            $this->alerts->alert('init:allow', 'redact.allow does not let through ' . implode(', ', $policy->refused) . ': passwords, tokens, keys, authorization and cookies never leave the app.');
        }

        return $policy;
    }

    private static function release(mixed $option): ?string
    {
        $release = Env::get('FITA_RELEASE') ?? self::filled($option);
        foreach (self::RELEASE_VARS as $var) {
            $release ??= Env::get($var);
        }

        return $release;
    }

    private static function service(mixed $option): string
    {
        return Env::get('FITA_SERVICE')
            ?? (is_string($option) ? self::filled(trim($option)) : null)
            ?? Env::get('OTEL_SERVICE_NAME')
            ?? self::packageName()
            ?? 'php';
    }

    /**
     * The app's package name, from the root composer.json (Composer keeps the name at runtime): `acme/checkout`
     * becomes `checkout`. The name of a framework skeleton does not count.
     */
    private static function packageName(): ?string
    {
        try {
            if (!class_exists(\Composer\InstalledVersions::class)) {
                return null;
            }
            $name = \Composer\InstalledVersions::getRootPackage()['name'];

            return in_array(strtolower($name), self::SKELETONS, true)
                ? null
                : self::filled(substr($name, (int) strrpos('/' . $name, '/')));
        } catch (\Throwable) {
            return null;
        }
    }

    /**
     * The region only checks the key's: data does not move between regions, so if the two disagree, the key's is
     * used, with a warning.
     */
    private function checkRegion(mixed $region, string $fromKey): void
    {
        if ($region === null || $region === '') {
            return;
        }
        $name = is_string($region) ? strtolower(trim($region)) : '';
        if (!in_array($name, self::REGIONS, true)) {
            $this->alerts->alert('init:region', 'the region ' . var_export(is_scalar($region) ? $region : gettype($region), true) . ' does not exist (br, us or de): using the one from the key, ' . $fromKey . '.');
        } elseif ($name !== $fromKey) {
            $this->alerts->alert('init:region', 'the key belongs to the region ' . $fromKey . ', not ' . $name . ': using the one from the key, because data does not move between regions.');
        }
    }

    /**
     * The `batch` option (`interval` in seconds, `max_items` and `max_bytes`), with the default as the cap and the
     * interval between 0.1 s and 60 s. Whatever goes beyond becomes the limit, with a warning.
     *
     * @return Batch
     */
    private function batch(mixed $option): array
    {
        $out = self::BATCH;
        if ($option === null) {
            return $out;
        }
        if (!is_array($option)) {
            $this->alerts->alert('init:batch', 'batch must be an array (interval, max_items, max_bytes): using the default.');

            return $out;
        }
        $problems = [];
        foreach ($option as $name => $value) {
            if (!array_key_exists($name, self::BATCH)) {
                $problems[] = 'batch.' . $name . ' does not exist (interval, max_items or max_bytes)';
                continue;
            }
            if (!is_int($value) && !is_float($value)) {
                $problems[] = 'batch.' . $name . ' is not a number, using ' . self::BATCH[$name];
                continue;
            }
            [$low, $high] = $name === 'interval' ? self::BATCH_INTERVAL : [1, self::BATCH[$name]];
            $clamped = is_nan((float) $value) ? $high : min($high, max($low, $value));
            if ($clamped != $value) {
                $problems[] = 'batch.' . $name . ' ' . $value . ' is outside ' . $low . ' to ' . $high . ', using ' . $clamped;
            }
            if ($name === 'interval') {
                $out['interval'] = (float) $clamped;
            } else {
                $out[$name] = (int) $clamped;
            }
        }
        if ($problems !== []) {
            $this->alerts->alert('init:batch', implode('; ', $problems) . '.');
        }

        return $out;
    }

    /**
     * The fraction of requests that become traces (`sample_rate`), between 0 and 1. `FITA_SAMPLE_RATE` wins over the
     * option; with neither, `null` (the tracing package's is used, or 1).
     */
    private function sampleRate(mixed $option): ?float
    {
        $env = Env::get('FITA_SAMPLE_RATE');
        $raw = $env ?? $option;
        $from = $env !== null ? 'FITA_SAMPLE_RATE' : 'sample_rate';
        if ($raw === null) {
            return null;
        }
        if (!is_numeric($raw) || !is_finite((float) $raw)) {
            $this->alerts->alert('init:sample_rate', $from . ' is not a number between 0 and 1: using 1.');

            return 1.0;
        }
        $rate = (float) $raw;
        if ($rate < 0.0 || $rate > 1.0) {
            $rate = min(1.0, max(0.0, $rate));
            $this->alerts->alert('init:sample_rate', $from . ' is outside 0 to 1: using ' . $rate . '.');
        }

        return $rate;
    }
}
