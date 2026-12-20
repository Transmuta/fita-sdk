<?php

// A process that leaves the four queues with a batch each (logs, errors, events and traces) for the end.
declare(strict_types=1);

require __DIR__ . '/boot.php';

\FitaSh\Fita::info('logs queue');
\FitaSh\Fita::captureError(new RuntimeException('errors queue'));
\FitaSh\Fita::identify('u_1', ['company' => 'Shop X']);
\FitaSh\Internal\Bridge::$sink?->sendSpans(['resource' => ['attributes' => []], 'scopeSpans' => []]);
