// The sending: a request through `dart:io`'s `HttpClient`, with the system's TLS verification (the SDK does not touch
// `badCertificateCallback`), a timeout, and without following redirects.
//
// Returns what to do: it worked, try again (network, 408, 429, 5xx, with `Retry-After` when it comes) or give up (the
// rest of the 4xx and the redirect: key rejected, plan without the product, invalid body, another address). Giving up
// means warning once and throwing it away: repeating a 401 does not fix it and would spend the user's battery and
// data plan.
//
// The `HttpClient` is created outside the app's `HttpOverrides`: the SDK's own requests do not go through the tracing
// nor through the test proxy the app may have put there.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// The cap on the wait between attempts, in seconds.
const maxBackoff = 5 * 60.0;

/// From how many bytes on the body goes gzipped.
const gzipFrom = 1024;

/// Whether the [body] is already in gzip, as a chunk of the session recording: no JSON begins like this.
bool isGzip(List<int> body) => body.length > 2 && body[0] == 0x1f && body[1] == 0x8b;

/// The result of a send.
class SendResult {
  /// A result.
  const SendResult(this.ok, this.retry, {this.retryAfter = -1, this.status = 0, this.code = ''});

  /// It worked.
  static const sent = SendResult(true, false);

  /// Try again (no network).
  static const again = SendResult(false, true);

  /// Fita confirmed it.
  final bool ok;

  /// It is worth trying again.
  final bool retry;

  /// The `Retry-After`, in seconds; negative when it did not come.
  final double retryAfter;

  /// The HTTP status.
  final int status;

  /// The rejection's code (`invalid_key`, `redirect`, `http_400`).
  final String code;
}

/// The answer to a request that reads the body.
class Response {
  /// An answer.
  const Response(this.status, this.body);

  /// The HTTP status.
  final int status;

  /// The body, or `null` when it was over the cap.
  final List<int>? body;
}

/// Who makes the requests. The tests replace it with a fake one.
abstract class Transport {
  /// A `POST` that never throws.
  Future<SendResult> send(String url, Map<String, String> headers, List<int> body);

  /// A `POST` that reads the answer up to [limit] bytes. Throws the network error.
  Future<Response> call(String url, Map<String, String> headers, List<int> body, int limit);

  /// A `GET` that reads the answer up to [limit] bytes. Throws the network error.
  Future<Response> get(String url, Map<String, String> headers, int limit);

  /// Closes the connections.
  void close() {}
}

class _Direct extends HttpOverrides {}

/// The real sending, through `dart:io`.
class HttpTransport extends Transport {
  /// With the timeout of each step of a request: connecting, receiving the answer and each piece of it.
  HttpTransport({Duration deadline = const Duration(seconds: 10)}) : _deadline = deadline;

  final Duration _deadline;
  HttpClient? _client;

  HttpClient get _http {
    return _client ??= HttpOverrides.runWithHttpOverrides<HttpClient>(() {
      final c = HttpClient()
        ..connectionTimeout = _deadline
        ..idleTimeout = const Duration(seconds: 15)
        ..autoUncompress = true
        // without the environment's proxy: the key goes straight to Fita
        ..findProxy = (_) => 'DIRECT';
      return c;
    }, _Direct());
  }

  // without a body, a GET
  Future<HttpClientResponse> _open(String url, Map<String, String> headers, List<int>? body, {bool zip = false}) async {
    final request = await _http.openUrl(body == null ? 'GET' : 'POST', Uri.parse(url)).timeout(_deadline);
    request
      ..followRedirects = false
      ..maxRedirects = 0
      ..persistentConnection = true;
    headers.forEach(request.headers.set);
    if (body != null) {
      var payload = body;
      final isZipped = isGzip(body);
      if (zip && !isZipped && body.length >= gzipFrom) payload = gzip.encode(body);
      if (isZipped || payload != body) request.headers.set('content-encoding', 'gzip');
      request.contentLength = payload.length;
      request.add(payload);
    }
    try {
      return await request.close().timeout(_deadline);
    } on TimeoutException {
      // without this, the connection to someone who receives and does not answer would stay open, and each attempt
      // would open another one
      request.abort();
      rethrow;
    }
  }

  Future<List<int>> _read(HttpClientResponse response, int limit) async {
    final out = BytesBuilder(copy: false);
    await for (final chunk in response.timeout(_deadline)) {
      final left = limit - out.length;
      if (left <= 0) break;
      out.add(chunk.length > left ? chunk.sublist(0, left) : chunk);
      if (out.length >= limit) break;
    }
    return out.takeBytes();
  }

  @override
  Future<SendResult> send(String url, Map<String, String> headers, List<int> body) async {
    try {
      final response = await _open(url, headers, body, zip: true);
      final status = response.statusCode;
      final raw = await _read(response, 4096);
      if (status >= 200 && status < 300) return SendResult.sent;
      // repeating does not change the destination: warns and throws it away, like a 4xx
      if (status >= 300 && status < 400) return SendResult(false, false, status: status, code: 'redirect');
      if (isTemporary(status)) {
        return SendResult(false, true, retryAfter: retryAfter(response.headers.value('retry-after')), status: status);
      }
      return SendResult(false, false, status: status, code: refusalCode(status, raw));
    } catch (_) {
      return SendResult.again;
    }
  }

  @override
  Future<Response> call(String url, Map<String, String> headers, List<int> body, int limit) =>
      _answer(url, headers, body, limit);

  @override
  Future<Response> get(String url, Map<String, String> headers, int limit) => _answer(url, headers, null, limit);

  Future<Response> _answer(String url, Map<String, String> headers, List<int>? body, int limit) async {
    final response = await _open(url, headers, body);
    final raw = await _read(response, limit + 1);
    return Response(response.statusCode, raw.length > limit ? null : raw);
  }

  @override
  void close() {
    _client?.close(force: true);
    _client = null;
  }
}

/// Whether the same request can work later.
bool isTemporary(int status) => status == 408 || status == 429 || (status >= 500 && status != 501);

/// The `Retry-After` in seconds (a number or an HTTP date), up to 5 min; negative when it cannot be used.
double retryAfter(String? header, [DateTime? now]) {
  final text = header?.trim() ?? '';
  if (text.isEmpty) return -1;
  double? seconds = double.tryParse(text);
  if (seconds == null) {
    try {
      final when = HttpDate.parse(text);
      seconds = when.difference(now ?? DateTime.now()).inMilliseconds / 1000.0;
    } catch (_) {
      return -1;
    }
  }
  if (seconds.isNaN || seconds <= 0) return -1;
  return min(seconds, maxBackoff);
}

/// The rejection's code in the body (`{"error": {"code": "…"}}`), or `http_<status>`.
String refusalCode(int status, List<int> body) {
  try {
    final parsed = jsonDecode(utf8.decode(body, allowMalformed: true));
    if (parsed is Map && parsed['error'] is Map) {
      final code = (parsed['error'] as Map)['code'];
      if (code is String) return code.length > 64 ? code.substring(0, 64) : code;
    }
  } catch (_) {
    // without a readable code
  }
  return 'http_$status';
}
