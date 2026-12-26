<?php

use Illuminate\Support\Facades\Artisan;
use Illuminate\Support\Facades\Event;
use Illuminate\Support\Facades\Log;
use Illuminate\Support\Facades\Schema;

// The job that fails: on the sync queue (the error goes back to whoever dispatched it) and in a real worker.
if (!class_exists('FitaFailingJob')) {
    final class FitaFailingJob implements Illuminate\Contracts\Queue\ShouldQueue
    {
        use Illuminate\Bus\Queueable;
        use Illuminate\Foundation\Bus\Dispatchable;
        use Illuminate\Queue\InteractsWithQueue;

        public int $tries = 1;

        public function handle(): void
        {
            Log::info('inside the failing job');

            throw new RuntimeException('broke in the job');
        }
    }
}

// The long-running processes: a queued job and an Octane request. After each one, what was collected has already been
// sent, with the process still alive (the test checks while the command waits).
Artisan::command('fita:job', function () {
    dispatch(function () {
        Log::info('in the job');
    });
    $this->line('dispatched');
    sleep(4);
});

Artisan::command('fita:octane', function () {
    require_once base_path('tests/stubs/octane.php');
    Event::dispatch(new Laravel\Octane\Events\RequestReceived());
    Log::info('in the Octane request');
    Event::dispatch(new Laravel\Octane\Events\RequestTerminated());
    $this->line('dispatched');
    sleep(4);
});

// Two Octane requests in the same process, one after the other.
Artisan::command('fita:octane-requests', function () {
    require_once base_path('tests/stubs/octane.php');
    foreach ([['/orders/1', 42], ['/orders/2', null]] as [$path, $person]) {
        $request = Illuminate\Http\Request::create('https://shop.example' . $path, 'PUT');
        Event::dispatch(new Laravel\Octane\Events\RequestReceived($request));
        Event::dispatch(new Illuminate\Routing\Events\RouteMatched(new Illuminate\Routing\Route('PUT', '/orders/{id}', []), $request));
        if ($person !== null) {
            Event::dispatch(new Illuminate\Auth\Events\Authenticated('web', new Illuminate\Auth\GenericUser(['id' => $person])));
        }
        Log::info('at ' . $path);
        $response = new Illuminate\Http\Response('', 202);
        Event::dispatch(new Illuminate\Foundation\Http\Events\RequestHandled($request, $response));
        Event::dispatch(new Laravel\Octane\Events\RequestTerminated($response));
    }
});

// The error the app says should not be reported (a job's 404 is one of them on Laravel).
Artisan::command('fita:job-ignored', function () {
    dispatch_sync(function () {
        abort(404, 'not to be reported');
    });
});

Artisan::command('fita:job-sync', function () {
    FitaFailingJob::dispatch()->onConnection('sync');
});

// Two tasks of the scheduler in the same process, the second one failing.
Artisan::command('fita:schedule', function () {
    $schedule = app(Illuminate\Console\Scheduling\Schedule::class);
    $schedule->call(function () {
        FitaSh\Fita::client()->setRequestUser(42);
        Log::info('in the first task');
    })->everyMinute()->name('first');
    $schedule->call(function () {
        Log::info('in the second task');
        throw new RuntimeException('broke in the task');
    })->everyMinute()->description('second');
    $this->call('schedule:run');
});

Artisan::command('fita:worker', function () {
    // the queue in the database (a sqlite of the test), and a real worker that takes one job and stops
    if (!Schema::hasTable('jobs')) {
        Schema::create('jobs', function ($table) {
            $table->id();
            $table->string('queue')->index();
            $table->longText('payload');
            $table->unsignedTinyInteger('attempts');
            $table->unsignedInteger('reserved_at')->nullable();
            $table->unsignedInteger('available_at');
            $table->unsignedInteger('created_at');
        });
    }
    FitaFailingJob::dispatch()->onConnection('database');
    $this->call('queue:work', ['connection' => 'database', '--once' => true, '--tries' => 1]);
    $this->line('worked');
});
