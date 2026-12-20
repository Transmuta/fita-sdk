<?php

declare(strict_types=1);

namespace FitaSh\Symfony;

use Symfony\Component\HttpKernel\CacheWarmer\CacheWarmerInterface;

/**
 * The route template (`/orders/{id}`) from the route's name, which is what Symfony gives in the request
 * (`_route`).
 *
 * The path is in the router's collection, which it does not load in production: building it on every request
 * would read all the route files. So it is read once, by the cache warmer (the deploy's `cache:warmup`, or
 * the kernel's first boot), and becomes a PHP file in the kernel's cache, which OPcache keeps. Without the
 * file and with no way to write it, the measurement has no route.
 *
 * @internal
 */
final class Routes implements CacheWarmerInterface
{
    private const FILE = '/fita_routes.php';

    /** @var array<string, string>|null */
    private ?array $paths = null;

    public function __construct(private readonly ?object $router, private readonly string $cacheDir, private readonly bool $debug)
    {
    }

    /** The template of the route with this name, or `null` if there is no way to know. */
    public function path(mixed $name): ?string
    {
        if (!is_string($name) || $name === '') {
            return null;
        }
        try {
            $this->paths ??= $this->load();
        } catch (\Throwable) {
            $this->paths = [];
        }

        return $this->paths[$name] ?? null;
    }

    /**
     * The routes from the cache file, which is written now if it does not exist yet.
     *
     * @return array<string, string>
     */
    private function load(): array
    {
        if ($this->debug) {
            // in development, routes change all the time
            return $this->read();
        }
        $file = $this->cacheDir . self::FILE;
        if (!is_file($file)) {
            if (!is_writable($this->cacheDir)) {
                return [];
            }
            $this->warmUp($this->cacheDir);
        }
        $paths = is_file($file) ? include $file : [];

        return is_array($paths) ? $paths : [];
    }

    /**
     * The routes from the router: reads all the app's route files.
     *
     * @return array<string, string>
     */
    private function read(): array
    {
        $paths = [];
        if ($this->router !== null && method_exists($this->router, 'getRouteCollection')) {
            foreach ($this->router->getRouteCollection()->all() as $name => $route) {
                $paths[(string) $name] = (string) $route->getPath();
            }
        }

        return $paths;
    }

    /** The deploy does not depend on this file. */
    public function isOptional(): bool
    {
        return true;
    }

    /**
     * Writes the routes to the kernel's cache.
     *
     * @return list<string> what Symfony should preload: nothing
     */
    public function warmUp(string $cacheDir, ?string $buildDir = null): array
    {
        try {
            // before the file: routes that fail to load do not leave an empty one behind
            $code = '<?php return ' . var_export($this->read(), true) . ';';
            $tmp = @tempnam($cacheDir, 'fita');
            if ($tmp !== false && (@file_put_contents($tmp, $code) === false || !@rename($tmp, $cacheDir . self::FILE))) {
                @unlink($tmp);
            }
            @chmod($cacheDir . self::FILE, 0666 & ~umask());
        } catch (\Throwable) {
            // Fita does not get in the way of the deploy
        }

        return [];
    }
}
