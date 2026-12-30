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
    // a value written by hand, in the place where the text of the query is cut
    Illuminate\Support\Facades\DB::select('select 1 /*' . str_repeat('x', 100) . '*/ as ' . str_repeat('a', 3970) . ", 'must-not-leak' as b");
    $base = (string) getenv('TEST_ECHO');
    // the same server under two names: only 127.0.0.1 is a traceparent target
    Illuminate\Support\Facades\Http::get($base . '/echo-target');
    Illuminate\Support\Facades\Http::get(str_replace('127.0.0.1', 'localhost', $base) . '/echo-other');

    return 'order ' . $id;
});

// How apps log their queries: in a listener, with the bindings in the message, in a list and in a field, and the query log.
Route::get('/queries', function () {
    $db = Illuminate\Support\Facades\DB::connection();
    $db->enableQueryLog();
    $db->listen(function (Illuminate\Database\Events\QueryExecuted $query): void {
        Log::info($query->sql, $query->bindings);
        Log::info($query->sql, ['bindings' => $query->bindings, 'time' => $query->time]);
        Log::info("Query: {$query->sql} | Bindings: " . implode(', ', $query->bindings) . " | Time: {$query->time}ms");
        Log::info($query->toRawSql());
    });
    $db->select("select ? as email, ? as age, 'must-not-leak' as c from sqlite_master where name = ?", ['ana@example.com', 41771, 'must-not-leak']);
    Log::info('query log', ['queries' => $db->getQueryLog()]);
    foreach (['json_encode', fn ($log) => var_export($log, true), fn ($log) => print_r($log, true)] as $write) {
        Log::info('query log ' . $write($db->getQueryLog()));
    }

    return 'ok';
});

// The checkout that breaks: the calls, the steps, the job in the middle, and a failed insert with the row in its message.
Route::get('/checkout/{id}', function (string $id) {
    Auth::setUser(new GenericUser(['id' => 42]));
    Fita::track('checkout.started');
    Log::info('cart opened');
    dispatch(function () {
        Log::info('in the job of the checkout');
    })->onConnection('sync');
    $base = (string) getenv('TEST_ECHO');
    Illuminate\Support\Facades\Http::post($base . '/orders/3f2b8c1e-9a4d-4c2b-8e1f-0a9b7c6d5e4f?token=must-not-leak');
    Illuminate\Support\Facades\DB::statement('create table if not exists orders (email text unique)');
    Illuminate\Support\Facades\DB::insert('insert into orders values (?)', ['ana@example.com']);
    Illuminate\Support\Facades\DB::insert('insert into orders values (?)', ['ana@example.com']);
});

Route::get('/healthz', function () {
    Log::info('health probed');

    return response('down', 503);
});

Route::get('/dispatch', function () {
    dispatch(function () {
        Log::info('in the job dispatched by the request');
    })->onConnection('sync');

    return 'ok';
});

// With route:cache, the file name of this closure is its whole source, with what is typed in it.
Route::get('/typed-in-the-source', function () {
    $coupon = 'must-not-leak on line 3';
    $total = fn (int $cents): int => $cents;
    try {
        $total('ten');
    } catch (TypeError $e) {
        Log::info('the total: ' . $e, ['why' => $e->getMessage(), 'json' => json_encode($e->getFile()), 'error' => $e]);
    }

    return $total('twenty');
});
