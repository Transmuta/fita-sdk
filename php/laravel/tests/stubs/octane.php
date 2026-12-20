<?php

// The Octane events, with only the name and what the SDK reads from them: the test does not start a Swoole or a
// RoadRunner, and the SDK listens to the events by their class name.
namespace Laravel\Octane\Events;

final class RequestReceived
{
    public function __construct(public readonly mixed $request = null)
    {
    }
}

final class RequestTerminated
{
    public function __construct(public readonly mixed $response = null)
    {
    }
}
