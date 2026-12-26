<?php

// An app that already sets up its own OpenTelemetry and adds Fita's processor: start uses the app's, without
// creating a second one. The processor is there twice and start is called twice: each span still goes once. Prints what the test checks, in JSON.
declare(strict_types=1);

require dirname(__DIR__, 2) . '/vendor/autoload.php';

use FitaSh\Fita;
use FitaSh\Tracing\SpanProcessor;
use FitaSh\Tracing\Tracing;
use OpenTelemetry\API\Globals;
use OpenTelemetry\SDK\Sdk;
use OpenTelemetry\SDK\Trace\SpanExporter\InMemoryExporter;
use OpenTelemetry\SDK\Trace\SpanProcessor\SimpleSpanProcessor;
use OpenTelemetry\SDK\Trace\TracerProvider;

$exporter = new InMemoryExporter();
$provider = new TracerProvider([new SimpleSpanProcessor($exporter), new SpanProcessor(), new SpanProcessor()]);
$scope = Sdk::builder()->setTracerProvider($provider)->buildAndRegisterGlobal();

Tracing::start();
Tracing::start();
$same = Globals::tracerProvider() === $provider;
Fita::init(['release' => 'v1', 'cache_dir' => false, 'flush_on_exit' => false]);
$span = $provider->getTracer('app')->spanBuilder('work')->startSpan();
$inner = $span->activate();
Fita::withUser('u1', static fn () => Fita::info('inside'));
$inner->detach();
$span->end();
echo json_encode(['same' => $same, 'app_exporter' => count($exporter->getSpans()), 'trace' => $span->getContext()->getTraceId()]), "\n";
Fita::close(5);
Tracing::shutdown();
$scope->detach();
