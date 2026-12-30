// Why a request got no answer (`failures`, in `contract/device_spans.json`), by the type of the error: `dart:io`'s, and
// Dio's, which wraps them and is read by the names of its fields (the SDK does not depend on it).
// ignore_for_file: avoid_dynamic_calls

import 'dart:async';
import 'dart:io';

import 'safe.dart';

/// The name was not found. Offline it is the same error, on Android and on iOS: only the system tells the two apart.
const lookupFailure = 'lookup';

/// The system has no way out (ENETDOWN and ENETUNREACH, on Android and on iOS): the numbers do not cross.
const _offline = {100, 101, 50, 51};

/// ETIMEDOUT, on Android and on iOS.
const _timedOut = {110, 60};

/// How deep an error can be inside others.
const _deepest = 5;

/// The kind of failure of [error]: one of the contract's, or [lookupFailure]. What cannot be told is `network`.
String failureOf(Object error) {
  Object? at = error;
  for (var i = 0; i < _deepest && at != null; i++) {
    final kind = _known(at) ?? _named(at);
    if (kind != null) return kind;
    at = _field(at, (e) => e.error);
  }
  return 'network';
}

/// The status of the answer Dio's error carries (`badResponse`: a 404 is an answer), or 0.
int statusOf(Object error) => switch (_field(error, (e) => e.response.statusCode)) {
  final int status => status,
  _ => 0,
};

String? _known(Object error) => switch (error) {
  TimeoutException() => 'timeout',
  SocketException() => _socket(error),
  // the other side, or the network, went away in the middle: nothing was refused
  HandshakeException(:final message) when message.contains('terminated during') => 'network',
  TlsException() => 'tls',
  // what `HttpClientRequest.abort` leaves
  HttpException(:final message) => message.contains('has been aborted') ? 'abort' : 'network',
  _ => null,
};

String _socket(SocketException error) {
  final code = error.osError?.errorCode;
  if (error.message.startsWith('Failed host lookup')) return lookupFailure;
  if (_offline.contains(code)) return 'offline';
  return _timedOut.contains(code) || error.message.contains('timed out') ? 'timeout' : 'network';
}

/// `DioException.type`.
String? _named(Object error) {
  final type = _field(error, (e) => e.type);
  if (type is! Enum) return null;
  return switch (type.name) {
    'cancel' => 'abort',
    'badCertificate' => 'tls',
    'connectionTimeout' || 'sendTimeout' || 'receiveTimeout' || 'transformTimeout' => 'timeout',
    _ => null,
  };
}

Object? _field(Object error, Object? Function(dynamic e) read) => attempt(() => read(error), null);
