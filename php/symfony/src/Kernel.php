<?php

declare(strict_types=1);

namespace App;

use Symfony\Bundle\FrameworkBundle\FrameworkBundle;
use Symfony\Bundle\FrameworkBundle\Kernel\MicroKernelTrait;
use Symfony\Bundle\MonologBundle\MonologBundle;
use Symfony\Bundle\SecurityBundle\SecurityBundle;
use Symfony\Component\DependencyInjection\Loader\Configurator\ContainerConfigurator;
use Symfony\Component\HttpKernel\Kernel as BaseKernel;
use Symfony\Component\Routing\Loader\Configurator\RoutingConfigurator;

/**
 * An app as `symfony new` creates it, with Monolog and Security, and the FitaBundle in `registerBundles` (in a real
 * app, `config/bundles.php`). Not another line from Fita.
 */
final class Kernel extends BaseKernel
{
    use MicroKernelTrait;

    public function registerBundles(): iterable
    {
        yield new FrameworkBundle();
        yield new MonologBundle();
        yield new SecurityBundle();
        yield new \FitaSh\Symfony\FitaBundle();
    }

    public function getProjectDir(): string
    {
        return dirname(__DIR__);
    }

    protected function configureContainer(ContainerConfigurator $container): void
    {
        $container->extension('framework', [
            'secret' => 'test-secret',
            'http_method_override' => false,
            'handle_all_throwables' => true,
            'php_errors' => ['log' => true],
            'router' => ['utf8' => true],
        ]);
        $container->extension('monolog', [
            'handlers' => [
                'file' => ['type' => 'stream', 'path' => '%kernel.logs_dir%/app.log', 'level' => 'debug'],
            ],
        ]);
        $container->extension('security', [
            'providers' => ['app' => ['id' => UserProvider::class]],
            'firewalls' => [
                'main' => ['lazy' => true, 'provider' => 'app', 'custom_authenticators' => [HeaderAuthenticator::class]],
            ],
        ]);
        // Fita's config, as in config/packages/fita.yaml (the test replaces the cache directory)
        $container->extension('fita', ['cache_dir' => '%env(default::TEST_FITA_CACHE)%']);
        $services = $container->services()->defaults()->autowire()->autoconfigure();
        $services->set(Controller::class)->public();
        $services->set(UserProvider::class);
        $services->set(HeaderAuthenticator::class);
        $services->set(CrashCommand::class);
    }

    protected function configureRoutes(RoutingConfigurator $routes): void
    {
        foreach (['log', 'crash', 'handled', 'not_found', 'user', 'warning', 'healthz'] as $name) {
            $routes->add($name, '/' . str_replace('_', '-', $name))->controller([Controller::class, $name]);
        }
        $routes->add('refund', '/refunds/{id}')->controller([Controller::class, 'refund']);
        $routes->add('order', '/orders/{id}')->controller([Controller::class, 'order']);
    }
}
