<?php

// The fake ingest, in a `php -S`: it keeps each request (one JSON line in FAKE_LOG) and answers with the plan
// (FAKE_PLAN: a JSON with, for each path, the list of answers, used in order). Without a plan, a POST waits FAKE_HOLD
// seconds before answering.
declare(strict_types=1);

$log = (string) getenv('FAKE_LOG');
$planFile = (string) getenv('FAKE_PLAN');
$path = (string) parse_url($_SERVER['REQUEST_URI'] ?? '/', PHP_URL_PATH);
$body = (string) file_get_contents('php://input');
if (($_SERVER['HTTP_CONTENT_ENCODING'] ?? '') === 'gzip') {
    $body = (string) gzdecode($body);
}
$headers = [];
foreach ($_SERVER as $k => $v) {
    if (str_starts_with($k, 'HTTP_')) {
        $headers[strtolower(str_replace('_', '-', substr($k, 5)))] = $v;
    }
}
if (isset($_SERVER['CONTENT_TYPE'])) {
    $headers['content-type'] = $_SERVER['CONTENT_TYPE'];
}
$fp = fopen($planFile, 'c+');
flock($fp, LOCK_EX);
$plan = json_decode((string) stream_get_contents($fp), true) ?: [];
$next = isset($plan[$path]) && $plan[$path] !== [] ? array_shift($plan[$path]) : null;
ftruncate($fp, 0);
rewind($fp);
fwrite($fp, json_encode($plan));
flock($fp, LOCK_UN);
fclose($fp);
file_put_contents($log, json_encode([
    'method' => $_SERVER['REQUEST_METHOD'],
    'uri' => $_SERVER['REQUEST_URI'],
    'path' => $path,
    'headers' => $headers,
    'body' => $body,
], JSON_UNESCAPED_SLASHES) . "\n", FILE_APPEND | LOCK_EX);
$hold = $next['sleep'] ?? ($_SERVER['REQUEST_METHOD'] === 'POST' ? (float) getenv('FAKE_HOLD') : 0.0);
if ($hold > 0) {
    usleep((int) ($hold * 1e6));
}
$status = $next['status'] ?? ($path === '/v1/flags/rules' ? 200 : 202);
http_response_code($status);
foreach ($next['headers'] ?? [] as $k => $v) {
    header($k . ': ' . $v);
}
if ($path === '/v1/flags/rules' && $next === null) {
    header('etag: "r1"');
    echo json_encode(['flags' => [[
        'key' => 'new-checkout', 'kind' => 'toggle', 'on' => true, 'fallback' => 'off', 'rest' => 'off',
        'variants' => [['key' => 'on', 'value' => 'true'], ['key' => 'off', 'value' => 'false']],
        'rules' => [['who' => ['kind' => 'everyone'], 'percent' => 100, 'split' => ['on' => 100]]],
    ]]]);
} else {
    echo $next['body'] ?? '{}';
}
