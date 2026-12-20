<?php

// An app with whatever package name the test gives (the one in the root composer.json), and nothing else: it writes
// the service the SDK found.
declare(strict_types=1);

namespace Composer {
    final class InstalledVersions
    {
        /** @return array{name: string} */
        public static function getRootPackage(): array
        {
            $name = (string) getenv('NAME');

            return $name !== '' ? ['name' => $name] : throw new \OutOfBoundsException('without composer.json');
        }
    }
}

namespace {
    require dirname(__DIR__, 2) . '/vendor/autoload.php';

    $client = new \FitaSh\Client();
    $client->init(['key' => 'fita_br_sec_test1234567890', 'cache_dir' => false, 'flush_on_exit' => false]);
    echo $client->resource()['service'];
}
