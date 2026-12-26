<?php

// A Fita that takes a while to confirm, and that serves any number of requests at the same time (the workers of
// `php -S` pile them up): `php slow-ingest.php <port> <seconds>`. It prints a line when it is up, and one per POST.
declare(strict_types=1);

$server = stream_socket_server('tcp://127.0.0.1:' . $argv[1]);
$hold = (float) $argv[2];
echo "up\n";
/** @var array<int, array{socket: resource, in: string, at: float|null}> $open */
$open = [];
while (true) {
    $read = [$server, ...array_column($open, 'socket')];
    $none = null;
    stream_select($read, $none, $none, 0, 5000);
    foreach ($read as $socket) {
        if ($socket === $server) {
            $new = stream_socket_accept($server);
            stream_set_blocking($new, false);
            $open[(int) $new] = ['socket' => $new, 'in' => '', 'at' => null];
            continue;
        }
        $data = (string) fread($socket, 65536);
        if ($data === '' && feof($socket)) {
            unset($open[(int) $socket]);
            continue;
        }
        $c = &$open[(int) $socket];
        $c['in'] .= $data;
        $end = strpos($c['in'], "\r\n\r\n");
        if ($end !== false && $c['at'] === null) {
            $length = preg_match('/content-length: (\d+)/i', $c['in'], $m) === 1 ? (int) $m[1] : 0;
            if (strlen($c['in']) - $end - 4 >= $length) {
                $c['at'] = microtime(true) + $hold;
            }
        }
        unset($c);
    }
    foreach ($open as $id => $c) {
        if ($c['at'] !== null && $c['at'] <= microtime(true)) {
            fwrite($c['socket'], "HTTP/1.1 202 Accepted\r\ncontent-length: 2\r\nconnection: close\r\n\r\n{}");
            fclose($c['socket']);
            echo strtok($c['in'], "\r"), "\n";
            unset($open[$id]);
        }
    }
}
