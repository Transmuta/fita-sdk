<?php

// Measures the coverage of a process that a test started (see Php.php): it goes in before the script, and writes what
// ran at its end. scripts/coverage.php puts it all together.
declare(strict_types=1);

(static function (): void {
    $dir = (string) get_cfg_var('fita.coverage');
    $save = static function () use ($dir): void {
        \pcov\stop();
        $files = array_filter(\pcov\waiting(), static fn (string $f): bool => preg_match('#/fita(-tracing)?/src/#', $f) === 1);
        $data = $files !== [] ? \pcov\collect(\pcov\inclusive, $files) : [];
        \pcov\clear();
        if ($data !== []) {
            file_put_contents($dir . '/' . bin2hex(random_bytes(8)) . '.json', json_encode($data));
        }
    };
    // The SDK sends in a shutdown function registered from inside another, to run last. This one has to run after it:
    // one step further.
    register_shutdown_function(static function () use ($save): void {
        register_shutdown_function(static function () use ($save): void {
            register_shutdown_function($save);
        });
    });
    \pcov\start();
})();
