<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The address of a request the app makes, as a step and a span carry it (`contract/breadcrumbs.json`): without the
 * query and the fragment (where tokens, emails and searches live) and without the user and password. The path keeps
 * its words and plain numbers, but not what can be a secret: on a webhook or bot host the whole path is hidden, and
 * elsewhere each segment that looks like a token, a key, an email or an id.
 *
 * @internal
 */
final class Address
{
    /** The hosts that carry the secret in the path; `*.` takes the subdomains. */
    private const SECRET_HOSTS = [
        'hooks.slack.com', 'discord.com', 'discordapp.com', 'api.telegram.org', 'webhook.office.com',
        '*.webhook.office.com', 'outlook.office.com',
    ];
    private const MIN_MIXED = 16;
    private const MIN_ANY = 32;

    /** The scheme, the user and password, the host with its port, and the path. */
    private const URL = '#\A(https?)://(?:[^/?\#\\\\]*@)?([^/?\#\\\\@\s]+)([^?\#]*)#i';

    /**
     * The clean address, or `''` for what is not one; another scheme keeps only its name. `$fullPath` keeps the path
     * whole.
     */
    public static function clean(string $url, bool $fullPath = false): string
    {
        if (preg_match(self::URL, $url, $m) !== 1) {
            return preg_match('#\A([a-z][a-z0-9+.-]*:)(?!//?\z)\S#i', $url, $m) === 1 && preg_match('#\Ahttps?:#i', $url) !== 1 ? strtolower($m[1]) : '';
        }
        $host = strtolower($m[2]);
        $origin = strtolower($m[1]) . '://' . $host;
        $path = $m[3] === '' ? '/' : str_replace('\\', '/', $m[3]);
        if ($fullPath) {
            return $origin . $path;
        }
        if (self::isSecretHost((string) preg_replace('/:\d*\z/', '', $host))) {
            return $origin . ($path === '/' ? '/' : '/' . Redact::REDACTED);
        }

        return $origin . implode('/', array_map(static fn (string $s): string => self::isSecret($s) ? Redact::REDACTED : $s, explode('/', $path)));
    }

    /** The clean address with its query, which goes through the redaction by name: what a span carries. */
    public static function cleanWithQuery(string $url, bool $fullPath): string
    {
        $clean = self::clean($url, $fullPath);
        $rest = explode('#', $url, 2)[0];
        $query = strpos($rest, '?');

        return $clean === '' || $query === false ? $clean : $clean . substr($rest, $query);
    }

    private static function isSecretHost(string $host): bool
    {
        foreach (self::SECRET_HOSTS as $secret) {
            if ($host === $secret || (str_starts_with($secret, '*.') && str_ends_with($host, substr($secret, 1)))) {
                return true;
            }
        }

        return false;
    }

    private static function isSecret(string $segment): bool
    {
        $size = strlen($segment);

        return $size >= self::MIN_ANY
            || str_contains($segment, '@') || str_contains($segment, ':') || str_contains($segment, '%40')
            || ($size >= self::MIN_MIXED && preg_match('/\d/', $segment) === 1 && preg_match('/[A-Za-z]/', $segment) === 1);
    }
}
