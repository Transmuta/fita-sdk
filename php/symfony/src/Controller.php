<?php

declare(strict_types=1);

namespace App;

use FitaSh\Fita;
use Psr\Log\LoggerInterface;
use Symfony\Component\HttpFoundation\Response;
use Symfony\Component\HttpKernel\Exception\NotFoundHttpException;

final class Controller
{
    public function __construct(private readonly LoggerInterface $logger)
    {
    }

    public function log(): Response
    {
        $this->logger->info('through Symfony Monolog, login {password}', ['order' => 7, 'password' => 'must-not-leak']);

        return new Response('ok');
    }

    public function order(string $id): Response
    {
        Fita::metric('orders.viewed', 1, ['gateway' => 'pix'], 'counter');

        return new Response('order ' . $id, 201);
    }

    public function crash(): Response
    {
        throw new \RuntimeException('broke on Symfony');
    }

    public function refund(string $id): Response
    {
        Fita::track('refund.asked');
        $this->logger->warning('about to break');

        throw new \RuntimeException('the refund broke');
    }

    public function healthz(): Response
    {
        $this->logger->info('health probed');

        return new Response('down', 503);
    }

    public function handled(): Response
    {
        $error = new \RuntimeException('sent and rethrown');
        Fita::captureError($error);

        throw $error;
    }

    public function not_found(): Response
    {
        throw new NotFoundHttpException('there is none');
    }

    public function user(): Response
    {
        $this->logger->info('with the user');

        return new Response(Fita::flag('does-not-exist', false) ? 'yes' : 'ok');
    }

    public function warning(): Response
    {
        trigger_error('PHP warning', E_USER_WARNING);

        return new Response('ok');
    }
}
