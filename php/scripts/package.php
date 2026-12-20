<?php

// What goes in each package (CI runs this after `composer archive --format=tar`): only the code (and the Laravel
// config), composer.json, the README and the license; the main one with no dependency at all, and the tracing one only
// with the main one and OpenTelemetry, with a minimum and a cap (^1.x); no Composer plugin and no script.
declare(strict_types=1);

$dir = $argv[1] ?? '/tmp/package';
$expected = ['fita' => [], 'fita-tracing' => ['fita-sh/fita', 'open-telemetry/api', 'open-telemetry/sdk']];
$fail = static function (string $message): never {
    fwrite(STDERR, $message . "\n");
    exit(1);
};
foreach ($expected as $name => $deps) {
    $archive = new PharData($dir . '/' . $name . '.tar');
    $files = [];
    foreach (new RecursiveIteratorIterator($archive) as $file) {
        $files[] = substr($file->getPathname(), strlen('phar://' . $dir . '/' . $name . '.tar/'));
    }
    sort($files);
    foreach ($files as $f) {
        if (preg_match('#^(src/[A-Za-z0-9/]+\.php|config/[a-z]+\.php|composer\.json|README\.md|LICENSE)$#', $f) !== 1) {
            $fail("$name: not expected: $f");
        }
        echo "$name: $f\n";
    }
    $json = json_decode((string) file_get_contents('phar://' . $dir . '/' . $name . '.tar/composer.json'), true);
    $require = $json['require'];
    unset($require['php']);
    $names = array_keys($require);
    sort($names);
    if ($names !== $deps) {
        $fail("$name: dependencies " . implode(', ', $names) . ', expected ' . implode(', ', $deps));
    }
    foreach ($require as $dep => $range) {
        if (str_starts_with($dep, 'open-telemetry/') && preg_match('#^\^1\.[0-9]+$#', $range) !== 1) {
            $fail("$name: $dep without a minimum and a cap: $range");
        }
    }
    if (($json['type'] ?? 'library') !== 'library' || isset($json['extra']['class'])) {
        $fail("$name: is a Composer plugin");
    }
    foreach (array_keys($json['scripts'] ?? []) as $event) {
        if (preg_match('/^(pre|post)-(install|update|autoload|package|root|create)/', $event) === 1) {
            $fail("$name: install script ($event)");
        }
    }
}
echo "the packages carry only what is expected.\n";
