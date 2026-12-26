<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The requests nobody is behind: the health probe and the scrape of the metrics (`contract/routine.json`), and a GET to
 * a static file (`contract/static-assets.json`). They become neither a trace nor a point of the request duration.
 *
 * @internal
 */
final class Routine
{
    public const DEFAULT_PATHS = ['/health', '/healthz', '/ready', '/readyz', '/livez', '/metrics'];

    private const STATIC_EXTENSION = '/\.(ico|png|jpg|jpeg|gif|svg|css|js|woff|woff2|ttf|eot|webp|avif)\z/';
    private const STATIC_FILES = ['/robots.txt', '/sitemap.xml', '/manifest.json', '/browserconfig.xml', '/_app/version.json'];
    private const BUILD_FOLDERS = ['/_app/immutable/', '/_next/static/', '/_nuxt/'];

    /** @param list<string> $paths the list in force (`paths`) */
    public function __construct(public readonly array $paths = self::DEFAULT_PATHS, public readonly bool $skipsStatic = true)
    {
    }

    /** Is the request one of those? */
    public function covers(mixed $method, mixed $path): bool
    {
        return is_string($path) && ($this->isIgnored($path) || ($this->skipsStatic && self::isStatic($method, $path)));
    }

    /**
     * The default list plus the app's.
     *
     * @param array<array-key, mixed> $extra
     * @return list<string>
     */
    public static function paths(array $extra): array
    {
        $own = array_filter($extra, static fn (mixed $p): bool => is_string($p) && trim($p) !== '');

        return array_values(array_unique([...self::DEFAULT_PATHS, ...array_map(static fn (string $p): string => self::normalize(trim($p)), $own)]));
    }

    /** With the leading slash and without the trailing one. */
    private static function normalize(string $path): string
    {
        return '/' . trim($path, '/');
    }

    /** Is the path one of the list, or under one of them? */
    private function isIgnored(string $path): bool
    {
        if ($this->paths === []) {
            return false;
        }
        $bare = self::routed(substr($path, 0, strcspn($path, '?#')));
        foreach ($this->paths as $ignored) {
            if ($bare === $ignored || str_starts_with($bare, $ignored . '/')) {
                return true;
            }
        }

        return false;
    }

    /**
     * The path as the server routes it: `.` and `..` resolved (escaped too) and the %-escapes decoded. Without it,
     * `/healthz/../admin` would pass for the probe, and the request to /admin would go untraced.
     */
    private static function routed(string $path): string
    {
        $out = [];
        foreach (explode('/', $path) as $segment) {
            $segment = rawurldecode($segment);
            if ($segment === '..') {
                array_pop($out);
            } elseif ($segment !== '.' && $segment !== '') {
                $out[] = $segment;
            }
        }

        return '/' . implode('/', $out);
    }

    private static function isStatic(mixed $method, string $path): bool
    {
        if (!is_string($method) || strtoupper($method) !== 'GET') {
            return false;
        }
        $bare = substr($path, 0, strcspn($path, '?#'));
        if (preg_match(self::STATIC_EXTENSION, $bare) === 1 || in_array($bare, self::STATIC_FILES, true)) {
            return true;
        }
        foreach (self::BUILD_FOLDERS as $folder) {
            if (str_starts_with($bare, $folder)) {
                return true;
            }
        }

        return false;
    }
}
