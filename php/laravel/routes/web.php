<?php

use FitaSh\Fita;
use Illuminate\Auth\GenericUser;
use Illuminate\Support\Facades\Auth;
use Illuminate\Support\Facades\Log;
use Illuminate\Support\Facades\Route;

Route::get('/log', function () {
    Log::info('through Laravel Log', ['order' => 7, 'password' => 'must-not-leak']);

    return 'ok';
});

Route::get('/crash', function () {
    throw new RuntimeException('broke on Laravel');
});

Route::get('/handled', function () {
    $error = new RuntimeException('sent and rethrown');
    Fita::captureError($error);

    throw $error;
});

Route::get('/shops/{shop}/registers/{id}', function (string $shop, string $id) {
    Fita::metric('orders.viewed', 1, ['gateway' => 'pix'], 'counter');
    // what the app leaves for after the response is not part of its duration
    app()->terminating(fn () => usleep(1500000));

    return response('register ' . $id, 201);
});

Route::get('/report', function () {
    report(new RuntimeException('reported by the app'));

    return 'ok';
});

Route::get('/user', function () {
    Auth::setUser(new GenericUser(['id' => 42, 'name' => 'Ana']));
    Log::info('with the user');

    return Fita::flag('does-not-exist', false) ? 'yes' : 'ok';
});

Route::get('/template', function () {
    // Laravel's single channel replaces the {names} with the values (replace_placeholders)
    Log::info('login of {username} with {password}', ['username' => 'ana', 'password' => 'must-not-leak']);

    return 'ok';
});

Route::get('/orders/{id}', function (string $id) {
    Illuminate\Support\Facades\DB::select('select ? as order_id', [$id]);
    $base = (string) getenv('TEST_ECHO');
    // the same server under two names: only 127.0.0.1 is a traceparent target
    Illuminate\Support\Facades\Http::get($base . '/echo-target');
    Illuminate\Support\Facades\Http::get(str_replace('127.0.0.1', 'localhost', $base) . '/echo-other');

    return 'order ' . $id;
});

Route::get('/dispatch', function () {
    dispatch(function () {
        Log::info('in the job dispatched by the request');
    })->onConnection('sync');

    return 'ok';
});
