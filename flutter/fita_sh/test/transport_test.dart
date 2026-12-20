// The real network against a server on the machine itself: what each answer means, the timeout, and how much of the
// answer the SDK reads.

import 'dart:convert';
import 'dart:io';

import 'package:fita_sh/src/transport.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';

void main() {
  late HttpServer server;
  late HttpTransport transport;
  late String url;
  void Function(HttpResponse response) answer = (_) {};

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      await request.drain<void>();
      answer(request.response);
      await request.response.close();
    });
    url = 'http://127.0.0.1:${server.port}/v1/logs';
    transport = HttpTransport();
  });
  tearDown(() async {
    transport.close();
    await server.close(force: true);
  });

  Future<SendResult> send() => transport.send(url, const {}, const [0x5b, 0x5d]);

  for (final (status, ok, retry) in [
    (200, true, false),
    (202, true, false),
    (400, false, false),
    (401, false, false),
    (413, false, false),
    (501, false, false),
    (408, false, true),
    (429, false, true),
    (500, false, true),
    (503, false, true),
  ]) {
    test(
      'a $status ${ok
          ? 'confirms'
          : retry
          ? 'tries again'
          : 'gives up'}',
      () async {
        answer = (response) => response.statusCode = status;
        final result = await send();
        expect((result.ok, result.retry), (ok, retry));
      },
    );
  }

  test('a rejection carries the code from the body, or the one from the status', () async {
    answer = (response) => response
      ..statusCode = 403
      ..write('{"error":{"code":"logs_disabled"}}');
    final result = await send();
    expect((result.status, result.code), (403, 'logs_disabled'));
    expect(refusalCode(403, utf8.encode('{"error":{"code":"${'x' * 100}"}}')), 'x' * 64);
    for (final body in ['', '<html>', '{"error":"no"}', '[]', '{"error":{"code":7}}']) {
      expect(refusalCode(400, utf8.encode(body)), 'http_400', reason: body);
    }
  });

  test('Retry-After in seconds or as a date, up to 5 min', () {
    final now = DateTime.utc(2026, 12, 19, 10);
    expect(retryAfter('7', now), 7);
    expect(retryAfter(HttpDate.format(now.add(const Duration(seconds: 30))), now), 30);
    expect(retryAfter('86400', now), maxBackoff);
    expect(retryAfter('Infinity', now), maxBackoff);
    for (final useless in [null, '', 'soon', '0', '-3', 'NaN', HttpDate.format(DateTime.utc(2020))]) {
      expect(retryAfter(useless, now), isNegative, reason: '$useless');
    }
  });

  test('an answer bigger than the cap is not read', () async {
    answer = (response) => response.write('x' * 100);
    expect((await transport.call(url, const {}, const [], 100)).body, hasLength(100));
    final long = await transport.call(url, const {}, const [], 99);
    expect((long.status, long.body), (200, null));
  });

  test('whoever receives and does not answer: returns on time, tries again and leaves no connection open', () async {
    final mute = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(mute.close);
    var closed = false;
    mute.listen((socket) => socket.listen((_) {}, onDone: () => closed = true, onError: (Object _) => closed = true));
    final impatient = HttpTransport(deadline: const Duration(milliseconds: 100));
    addTearDown(impatient.close);
    final result = await impatient.send('http://127.0.0.1:${mute.port}/', const {}, const [1]);
    expect((result.ok, result.retry), (false, true));
    expect(await eventually(() => closed), isTrue);
  });

  test('with nobody on the other side, the send tries again, and the call throws the network error', () async {
    const nobody = 'http://127.0.0.1:1/';
    expect((await transport.send(nobody, const {}, const [])).retry, isTrue);
    await expectLater(transport.call(nobody, const {}, const [], 10), throwsA(isA<SocketException>()));
  });
}
