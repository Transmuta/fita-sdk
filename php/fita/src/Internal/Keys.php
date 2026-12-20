<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The project's key and the ingest host (https://fita.sh/docs/sdk, "Configuration").
 *
 * The key says the region and the kind: `fita_<region>_sec_…` (the secret one, only on the server) and
 * `fita_<region>_pub_…` (the public one, in the browser and on phones). The public api key
 * (`fita_<region>_api_…`) does not send data, and is rejected here so it does not end up in the wrong place.
 *
 * The host is the region's (`https://in-br.fita.sh`) or the `host` from the configuration, which can only be
 * HTTPS. HTTP is only allowed for the local machine (`localhost`, `127.0.0.1`, `[::1]`), in development: the
 * key goes in every request, and must not cross the network unencrypted.
 *
 * @internal
 */
final class Keys
{
    private const DEFAULT_PORTS = ['http' => 80, 'https' => 443];

    /**
     * The parsed key (`['value' => …, 'region' => …, 'kind' => 'secret'|'public']`), or the reason, as text,
     * why it cannot be used.
     *
     * @return array{value: string, region: string, kind: string}|string
     */
    public static function parse(#[\SensitiveParameter] mixed $raw): array|string
    {
        if (!is_string($raw) || trim($raw) === '') {
            return 'no key';
        }
        $value = trim($raw);
        if (preg_match('/^fita_[a-z]{2}_api_/', $value) === 1) {
            return 'the public api key does not send data: use the ingest key of the project';
        }
        if (preg_match('/^fita_([a-z]{2})_(sec|pub)_[A-Za-z0-9_-]{8,200}$/D', $value, $m) !== 1) {
            return 'the key does not have the format of a Fita key (fita_br_sec_… or fita_br_pub_…)';
        }

        return ['value' => $value, 'region' => $m[1], 'kind' => $m[2] === 'sec' ? 'secret' : 'public'];
    }

    /** The ingest host, with no trailing slash, or `null` if it is not safe. */
    public static function safeHost(mixed $raw): ?string
    {
        if (!is_string($raw)) {
            return null;
        }
        $text = trim($raw);
        if ($text === '' || preg_match('/[\x00-\x20\x7f]/', $text) === 1) {
            return null;
        }
        // no `?` and no `#`: the path of each request would end up inside the query
        if (preg_match('~^([A-Za-z][A-Za-z0-9+.-]*)://([^/?#]*)([^?#]*)$~D', $text, $m) !== 1) {
            return null;
        }
        $scheme = strtolower($m[1]);
        $authority = self::authority($m[2]);
        if ($authority === null) {
            return null;
        }
        [$host, $port] = $authority;
        if ($scheme !== 'https' && !($scheme === 'http' && in_array($host, ['localhost', '127.0.0.1', '[::1]'], true))) {
            return null;
        }
        $suffix = $port !== null && $port !== self::DEFAULT_PORTS[$scheme] ? ':' . $port : '';

        return rtrim($scheme . '://' . $host . $suffix . $m[3], '/');
    }

    /**
     * The machine (in lowercase, and in ASCII if the name has accents) and the port of an address, or `null` if it
     * cannot be used. With a user and password (`@`), it cannot; of IPv6, only the local machine.
     *
     * @return array{0: string, 1: ?int}|null
     */
    private static function authority(string $text): ?array
    {
        if (preg_match('/^(\[[0-9A-Fa-f:.]+\]|[^:@\[]+)(?::([0-9]{1,5}))?$/D', $text, $m) !== 1) {
            return null;
        }
        $host = strtolower($m[1]);
        $port = isset($m[2]) ? (int) $m[2] : null;
        if ($port !== null && ($port < 1 || $port > 65535)) {
            return null;
        }
        if ($host[0] === '[') {
            return $host === '[::1]' ? [$host, $port] : null;
        }
        if (preg_match('/[^\x00-\x7f]/', $host) === 1) {
            // without the intl extension, there is no way to know which machine it is
            $host = function_exists('idn_to_ascii') ? (string) idn_to_ascii($host, IDNA_DEFAULT, INTL_IDNA_VARIANT_UTS46) : '';
        }

        return preg_match('/^[a-z0-9.-]+$/D', $host) === 1 ? [$host, $port] : null;
    }

    /** The host of the key's region. */
    public static function regionHost(string $region): string
    {
        return 'https://in-' . $region . '.fita.sh';
    }
}
