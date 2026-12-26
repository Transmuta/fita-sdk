<?php

declare(strict_types=1);

namespace FitaSh\Symfony;

use FitaSh\Fita;
use FitaSh\Monolog\Handler;
use Symfony\Component\Config\Definition\Configurator\DefinitionConfigurator;
use Symfony\Component\DependencyInjection\ContainerBuilder;
use Symfony\Component\DependencyInjection\ContainerInterface;
use Symfony\Component\DependencyInjection\Loader\Configurator\ContainerConfigurator;
use Symfony\Component\DependencyInjection\Reference;
use Symfony\Component\HttpKernel\Bundle\AbstractBundle;

/**
 * Fita on Symfony (6.4, 7 and 8), in one step: the bundle in `config/bundles.php` and `FITA_KEY` in `.env`.
 *
 * ```php
 * // config/bundles.php
 * return [
 *     // ...
 *     FitaSh\Symfony\FitaBundle::class => ['all' => true],
 * ];
 * ```
 *
 * - starts the SDK when the kernel boots, with the `fita` config (optional: `config/packages/fita.yaml`);
 * - adds the Monolog handler to the `monolog` config (the `fita` handler, on every channel), and logs keep
 *   going where they already went;
 * - sends an error that reaches `kernel.exception` without a response (a 4xx from `HttpException` is not),
 *   only once, even if the app also called `Fita::captureError`, and the errors from commands and from
 *   Messenger;
 * - attaches the authenticated user (the `getId()` of the token's user, never the identifier, which is
 *   usually the email) to the logs, errors and flags for the rest of the request;
 * - an error carries its request's last steps, the method and the route's path with the `{parameters}`, never the
 *   address;
 * - sends what was collected on `kernel.terminate`, after the response has been delivered, and at the end of
 *   each command and each Messenger message;
 * - measures the duration of each request (`http.server.request.duration`), by route (the path with the
 *   `{parameters}`, read from the router once, into the kernel's cache), method and status;
 * - with `fita-sh/fita-tracing`, the request becomes a trace, from the moment it arrived, and a Messenger message
 *   continues the trace of whoever sent it.
 *
 * This class extends Symfony's and is only loaded by it: the package does not depend on `symfony/*`, and
 * outside Symfony nothing here is read.
 */
final class FitaBundle extends AbstractBundle
{
    /** The `Fita::init` options that the config accepts. */
    private const OPTIONS = [
        'key', 'host', 'region', 'service', 'env', 'release', 'log_level', 'sample_rate', 'batch', 'redact', 'cache_dir', 'metrics',
        'flags_interval', 'burst', 'ignore_errors', 'breadcrumbs', 'keep_properties', 'ignore_paths', 'trace_routine',
        'ignore_static_assets', 'trace_propagation_targets',
    ];

    protected string $extensionAlias = 'fita';

    /** The kernel can boot again (a test, a worker that renews itself), and Fita starts only once. */
    private static bool $started = false;

    public function configure(DefinitionConfigurator $definition): void
    {
        $definition->rootNode()
            ->children()
                ->scalarNode('key')->defaultNull()->info('the secret key; without it, FITA_KEY')->end()
                ->scalarNode('host')->defaultNull()->end()
                ->scalarNode('region')->defaultNull()->end()
                ->scalarNode('service')->defaultNull()->end()
                ->scalarNode('env')->defaultNull()->info('without it, FITA_ENV or the one from the kernel (prod is production, dev is development)')->end()
                ->scalarNode('release')->defaultNull()->end()
                ->scalarNode('log_level')->defaultNull()->end()
                ->scalarNode('sample_rate')->defaultNull()->end()
                ->variableNode('batch')->defaultNull()->end()
                ->variableNode('redact')->defaultNull()->end()
                ->variableNode('cache_dir')->defaultNull()->end()
                ->scalarNode('metrics')->defaultNull()->info('all (the default), app (only the ones from Fita::metric) or off')->end()
                ->scalarNode('flags_interval')->defaultNull()->info('how often the flag rules are refreshed, in seconds: 30, from 1 to 3600')->end()
                ->variableNode('burst')->defaultNull()->info('the cap on logs: { max: 10000, period: 5 }, or false')->end()
                ->variableNode('ignore_errors')->defaultNull()->info('a list of pieces of the text, or { regex: "#...#" }')->end()
                ->variableNode('breadcrumbs')->defaultNull()->info('the last steps in an error: true, false or { full_paths: true }')->end()
                ->variableNode('keep_properties')->defaultNull()->info('the user properties that Fita::identify also sends')->end()
                ->variableNode('ignore_paths')->defaultNull()->info('more paths, besides the health probe and the metrics scrape, out of traces and metrics')->end()
                ->booleanNode('trace_routine')->defaultNull()->info('true keeps the health probe and the metrics scrape')->end()
                ->booleanNode('ignore_static_assets')->defaultNull()->info('false keeps the static files')->end()
                ->booleanNode('monolog')->defaultTrue()->info('the fita handler in the monolog config')->end()
                ->booleanNode('errors')->defaultTrue()->end()
                ->booleanNode('user')->defaultTrue()->info('the authenticated user (only getId())')->end()
                ->booleanNode('tracing')->defaultTrue()->info('with fita-sh/fita-tracing, the request becomes a trace')->end()
                ->variableNode('trace_propagation_targets')->defaultNull()->info('who receives the traceparent in outgoing calls: hosts, *.domain, the beginning of a URL')->end()
            ->end();
    }

    public function prependExtension(ContainerConfigurator $container, ContainerBuilder $builder): void
    {
        if (!$builder->hasExtension('monolog')) {
            return;
        }
        foreach ($builder->getExtensionConfig('fita') as $config) {
            if (is_array($config) && ($config['monolog'] ?? true) === false) {
                return;
            }
        }
        $builder->prependExtensionConfig('monolog', [
            'handlers' => ['fita' => ['type' => 'service', 'id' => 'fita.monolog_handler']],
        ]);
    }

    /** @param array<string, mixed> $config */
    public function loadExtension(array $config, ContainerConfigurator $container, ContainerBuilder $builder): void
    {
        $options = [];
        foreach (self::OPTIONS as $name) {
            if (($config[$name] ?? null) !== null && $config[$name] !== '' && $config[$name] !== []) {
                $options[$name] = $config[$name];
            }
        }
        $builder->setParameter('fita.options', $options);
        $builder->setParameter('fita.tracing', [
            'enabled' => (bool) $config['tracing'],
        ]);
        $container->services()
            ->set('fita.monolog_handler', Handler::class)
            ->set('fita.routes', Routes::class)
                ->args([
                    new Reference('router', ContainerInterface::NULL_ON_INVALID_REFERENCE),
                    '%kernel.cache_dir%',
                    '%kernel.debug%',
                ])
                ->tag('kernel.cache_warmer')
            ->set('fita.subscriber', Subscriber::class)
                ->args([
                    new Reference('fita.routes'),
                    new Reference('security.token_storage', ContainerInterface::NULL_ON_INVALID_REFERENCE),
                    (bool) $config['user'],
                    (bool) $config['errors'],
                ])
                ->tag('kernel.event_subscriber');
    }

    public function boot(): void
    {
        try {
            $container = $this->container;
            if ($container === null || self::$started) {
                return;
            }
            self::$started = true;
            $options = $container->hasParameter('fita.options') ? (array) $container->getParameter('fita.options') : [];
            $env = $container->hasParameter('kernel.environment') ? $container->getParameter('kernel.environment') : null;
            if (!isset($options['env']) && is_string($env)) {
                $options['env'] = ['prod' => 'production', 'dev' => 'development'][$env] ?? $env;
            }
            // With Symfony's ErrorHandler (debug mode), PHP warnings already become logs through Monolog (the
            // `php` channel), and Fita does not capture them a second time; without it, it does.
            $options['php_errors'] = !self::symfonyHandlesErrors();
            Fita::init($options);
            $tracing = $container->hasParameter('fita.tracing') ? (array) $container->getParameter('fita.tracing') : [];
            if (($tracing['enabled'] ?? true) && class_exists(\FitaSh\Tracing\Tracing::class)) {
                \FitaSh\Tracing\Tracing::start([
                    'request' => false,
                    'sample_rate' => isset($options['sample_rate']) && is_numeric($options['sample_rate']) ? (float) $options['sample_rate'] : null,
                ]);
            }
        } catch (\Throwable $error) {
            error_log('[fita] Fita did not start on Symfony, and the app carries on: ' . $error->getMessage());
        }
    }

    private static function symfonyHandlesErrors(): bool
    {
        $current = set_error_handler(static fn (): bool => false);
        restore_error_handler();

        return is_array($current) && $current[0] instanceof \Symfony\Component\ErrorHandler\ErrorHandler;
    }
}
