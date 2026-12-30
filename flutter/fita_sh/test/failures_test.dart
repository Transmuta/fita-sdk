// Why a request got no answer: the errors of `dart:io`, and Dio's, which has the same fields as the ones here.
// They are looked up by name, which the analyzer does not see.
// ignore_for_file: unreachable_from_main

import 'dart:async';
import 'dart:io';

import 'package:fita_sh/src/failures.dart';
import 'package:flutter_test/flutter_test.dart';

enum DioExceptionType {
  connectionTimeout,
  sendTimeout,
  receiveTimeout,
  badCertificate,
  badResponse,
  cancel,
  connectionError,
  unknown,
}

class DioException implements Exception {
  DioException(this.type, {this.error, this.response});

  final DioExceptionType type;
  final Object? error;
  final Object? response;
}

class Answer {
  Answer(this.statusCode);

  final Object? statusCode;
}

class Hostile implements Exception {
  Object get type => throw StateError('type');
  Object get error => throw StateError('error');
}

class Endless implements Exception {
  Object get error => this;
}

SocketException socket(int code, [String message = 'Connection failed']) =>
    SocketException(message, osError: OSError('', code));

void main() {
  final cases = <(String, Object, String)>[
    ('the time ran out, in Dart', TimeoutException('x'), 'timeout'),
    ('in the connection', const SocketException('HTTP connection timed out after 0:00:10.000000'), 'timeout'),
    ('in Android\'s system', socket(110), 'timeout'),
    ('in iOS\'s system', socket(60), 'timeout'),
    ('no network on Android', socket(101), 'offline'),
    ('no network on iOS', socket(51), 'offline'),
    ('the name was not found', socket(7, "Failed host lookup: 'api.shop.example'"), lookupFailure),
    ('refused by the other side', socket(111, 'Connection refused'), 'network'),
    ('dropped in the middle', const HttpException('Connection closed before full header was received'), 'network'),
    ('a certificate that is not good', const HandshakeException('Handshake error in client'), 'tls'),
    ('another TLS error', const TlsException('Failure trusting builtin roots'), 'tls'),
    (
      'the network went away in the handshake',
      const HandshakeException('Connection terminated during handshake'),
      'network',
    ),
    ('the app gave up', const HttpException('Request has been aborted'), 'abort'),
    ('something else', StateError('x'), 'network'),
    ('one whose fields throw', Hostile(), 'network'),
    ('one inside itself', Endless(), 'network'),
    ('Dio: canceled', DioException(DioExceptionType.cancel), 'abort'),
    ('Dio: connecting', DioException(DioExceptionType.connectionTimeout), 'timeout'),
    ('Dio: sending', DioException(DioExceptionType.sendTimeout), 'timeout'),
    ('Dio: receiving', DioException(DioExceptionType.receiveTimeout), 'timeout'),
    ('Dio: the certificate', DioException(DioExceptionType.badCertificate), 'tls'),
    ('Dio: what is inside', DioException(DioExceptionType.connectionError, error: socket(101)), 'offline'),
    ('Dio: nothing inside', DioException(DioExceptionType.unknown), 'network'),
  ];
  for (final (what, error, kind) in cases) {
    test('$what: $kind', () => expect(failureOf(error), kind));
  }

  test('an answer inside Dio\'s error is an answer', () {
    expect(statusOf(DioException(DioExceptionType.badResponse, response: Answer(404))), 404);
    expect(statusOf(DioException(DioExceptionType.badResponse, response: Answer('404'))), 0);
    expect(statusOf(DioException(DioExceptionType.unknown)), 0);
    expect(statusOf(StateError('x')), 0);
  });
}
