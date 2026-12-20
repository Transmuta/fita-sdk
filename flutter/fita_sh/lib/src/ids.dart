// The ids the SDK creates, all from the cryptographic generator: the device's and the visit's, the error
// event's, the ones in the `traceparent` and the one in a batch's file.

import 'dart:math';

final _random = Random.secure();

/// An id of 22 lowercase letters and digits: the device's and the visit's.
String randomId() {
  const alphabet = 'abcdefghijklmnopqrstuvwxyz0123456789';
  return String.fromCharCodes([for (var i = 0; i < 22; i++) alphabet.codeUnitAt(_random.nextInt(alphabet.length))]);
}

/// [bytes] random bytes in hexadecimal, two lowercase characters per byte.
String hex(int bytes) {
  final sb = StringBuffer();
  for (var i = 0; i < bytes; i++) {
    sb.write(_random.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString();
}
