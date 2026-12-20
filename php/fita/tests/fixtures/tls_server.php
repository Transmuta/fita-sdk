<?php

// A TLS server with a certificate made on the spot (which nobody signed): the SDK has to refuse it.
declare(strict_types=1);

[$_, $port, $cert] = $argv;
$server = stream_socket_server('tls://127.0.0.1:' . $port, $errno, $errstr, STREAM_SERVER_BIND | STREAM_SERVER_LISTEN, stream_context_create([
    'ssl' => ['local_cert' => $cert, 'verify_peer' => false],
]));
echo "ready\n";
for ($i = 0; $i < 4; $i++) {
    $conn = @stream_socket_accept($server, 10);
    if ($conn === false) {
        continue;
    }
    @fread($conn, 65536);
    @fwrite($conn, "HTTP/1.1 202 Accepted\r\ncontent-length: 2\r\nconnection: close\r\n\r\n{}");
    @fclose($conn);
}
