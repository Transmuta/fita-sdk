// The errors an app really gets: from the network, from a plugin, from a database, from several futures at once.

import 'dart:async';
import 'dart:io';

import 'package:fita_sh/src/error_details.dart';
import 'package:fita_sh/src/errors.dart';
import 'package:fita_sh/src/redact.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

// the fields are read by their name, and no test calls them
// ignore_for_file: unreachable_from_main

/// The shape of postgres' ServerException.
class ServerError implements Exception {
  String get message => 'duplicate key value violates unique constraint "users_email_key"';
  String get detail => 'Key (email)=(ana@shop.example) already exists.';
  String get code => '23505';
  String get tableName => 'users';
  String get constraintName => 'users_email_key';

  @override
  String toString() => 'Severity.error $code: $message detail: $detail table: $tableName';
}

/// The shape of sqlite3's SqliteException.
class SqliteError implements Exception {
  String get message => 'UNIQUE constraint failed: users.email';
  String get explanation => 'constraint failed';
  String get causingStatement => "INSERT INTO users VALUES ('ana@shop.example')";
  String get code => 'sqlite_error';
  int get extendedResultCode => 2067;

  @override
  String toString() =>
      'SqliteException($extendedResultCode): $message, $explanation\n  Causing statement: $causingStatement, '
      'parameters: ana@shop.example';
}

/// The shape of Dio's DioException.
class ClientError implements Exception {
  ClientError(this.error);

  final Object? error;
  String? get message => null;

  @override
  String toString() => 'ClientError: the request failed';
}

/// An error that breaks on every read.
class Broken implements Exception {
  @override
  String toString() => throw StateError('no text');

  @override
  Object? noSuchMethod(Invocation invocation) => throw StateError('no field');
}

void main() {
  Map<String, Object?> last(Object? error) => exceptionValues(error, null).last;

  test('the network: the address goes apart, and the message is always the same', () {
    final error = SocketException(
      'Connection refused',
      osError: const OSError('Connection refused', 111),
      address: InternetAddress('10.0.0.7'),
      port: 53122,
    );
    expect(last(error)['value'], 'Connection refused: Connection refused');
    expect(errorDetails(error), {'error.errno': 111, 'error.address': '10.0.0.7'});
    final http = HttpException('Connection closed', uri: Uri.parse('https://api.shop.example/orders?cpf=1'));
    expect(last(http)['value'], 'Connection closed');
    expect(errorDetails(http), {'error.hostname': 'api.shop.example'});
  });

  test('a plugin: the code goes, and what is in details does not', () {
    final error = PlatformException(code: 'card_declined', message: 'Declined', details: {'holder': 'Ana Souza'});
    expect(last(error)['value'], 'Declined');
    expect(errorDetails(error), {'error.code': 'card_declined'});
    expect(last(PlatformException(code: 'no_message', details: 'Ana Souza'))['value'], 'no_message');
    expect('${redact({'error': error}, Policy())}', isNot(contains('Ana Souza')));
  });

  test('a database: the constraint goes, and the values of the row do not, in the error or in a text', () {
    for (final error in <Object>[ServerError(), SqliteError()]) {
      final event = '${exceptionValues(error, null)} ${errorDetails(error)}';
      expect(event, isNot(contains('ana@')));
      expect(redactText('could not save: $error', Policy()), isNot(contains('ana@')));
      expect('${redact({'error': error}, Policy())}', isNot(contains('ana@')));
    }
    expect(errorDetails(ServerError()), {
      'error.code': '23505',
      'error.table': 'users',
      'error.constraint': 'users_email_key',
    });
    expect(errorDetails(SqliteError()), {'error.code': 2067});
    expect(last(SqliteError())['value'], 'UNIQUE constraint failed: users.email, constraint failed');
  });

  test('the texts of each driver lose the statement and the row, and keep the reason', () {
    const texts = {
      "DatabaseException(UNIQUE constraint failed: users.email (code 2067)) sql 'INSERT INTO users (email) VALUES (?)' "
              'args [ana@shop.example]':
          "DatabaseException(UNIQUE constraint failed: users.email (code 2067)) sql '[redacted]",
      'near "ana": syntax error (code 1 SQLITE_ERROR): , while compiling: SELECT * FROM users WHERE name = ana':
          'near "ana": syntax error (code 1 SQLITE_ERROR): , while compiling: [redacted]',
      'near "\'ana@shop.example\'": syntax error': 'near "[redacted]": syntax error',
      'near "FORM": syntax error': 'near "FORM": syntax error',
      'near ""ana"": syntax error': 'near "[redacted]": syntax error',
      'syntax error at or near "\'ana@shop.example\'"': 'syntax error at or near "[redacted]"',
      'syntax error at or near "wher" detail: x': 'syntax error at or near "wher" detail: x',
      'unrecognized token: "\'ana"b", SQL logic error': 'unrecognized token: "[redacted]", SQL logic error',
      'invalid input syntax for type integer: "ana"': 'invalid input syntax for type integer: "[redacted]"',
      'invalid input value for enum mood: "ana" hint: x': 'invalid input value for enum mood: "[redacted]" hint: x',
      'date/time field value out of range: "1/1/99999"': 'date/time field value out of range: "[redacted]"',
      'value "99999999999" is out of range for type integer': 'value "[redacted]" is out of range for type integer',
      'the store near "Ana" is open': 'the store near "Ana" is open',
      'detail: Key (email)=(a) b@shop.example) already exists.': 'detail: Key (email)=([redacted]) already exists.',
      'Key (id)=(1) is not present in table "users". Key (id)=(2':
          'Key (id)=([redacted]) is not present in table "users". Key (id)=([redacted]',
      'detail: Failing row contains (1, ana@shop.example, null). table: users':
          'detail: Failing row contains ([redacted]). table: users',
      'the Key (of the door) is here': 'the Key (of the door) is here',
      'failed: PlatformException(sign_in, refused, {name: Ana Souza}, at x(y)) again':
          'failed: PlatformException(sign_in, refused, [redacted]) again',
      'failed: PlatformException(sign_in, refused, by the bank, null, null)':
          'failed: PlatformException(sign_in, refused, by the bank, null, null)',
      'PlatformException(sign_in': 'PlatformException(sign_in',
      'PlatformException(a, b)': 'PlatformException(a, b)',
    };
    for (final MapEntry(key: text, value: expected) in texts.entries) {
      expect(redactText(text, Policy()), expected);
    }
  });

  test('several futures: each error comes right before the group, which says what they were', () async {
    Future<int> broken(String text) async => throw StateError(text);
    for (final run in <Future<Object?> Function()>[
      () => (broken('one'), broken('two')).wait,
      () => [broken('one'), broken('two')].wait,
    ]) {
      try {
        await run();
        fail('it should have thrown');
      } on ParallelWaitError<Object?, Object?> catch (e, stack) {
        final values = exceptionValues(e, stack);
        expect([for (final v in values) v['value']], ['two', 'one', 'one; two']);
        expect(values.first['stacktrace'], isNotNull, reason: 'each one with its own stack');
        expect(values.last['type'], 'ParallelWaitError');
      }
    }
  });

  test('up to the nine futures that wait takes', () async {
    Future<int> broken(String text) async => throw StateError(text);
    Future<int> fine() async => 1;
    for (final run in <Future<Object?> Function()>[
      () => (fine(), fine(), broken('x')).wait,
      () => (fine(), fine(), fine(), broken('x')).wait,
      () => (fine(), fine(), fine(), fine(), broken('x')).wait,
      () => (fine(), fine(), fine(), fine(), fine(), broken('x')).wait,
      () => (fine(), fine(), fine(), fine(), fine(), fine(), broken('x')).wait,
      () => (fine(), fine(), fine(), fine(), fine(), fine(), fine(), broken('x')).wait,
      () => (fine(), fine(), fine(), fine(), fine(), fine(), fine(), fine(), broken('x')).wait,
    ]) {
      final error = await run().then<Object?>((_) => null, onError: (Object e) => e);
      expect([for (final v in exceptionValues(error, null)) v['value']], ['x', 'x']);
    }
  });

  test('an app\'s own error with details keeps its text, without them', () {
    expect(last(_Detailed())['value'], 'payment refused for [redacted]');
  });

  test('an AsyncError is what it carries, with the stack it had', () {
    final stack = StackTrace.fromString('#0      pay (package:shop/pay.dart:10:5)');
    final value = last(AsyncError(StateError('no balance'), stack));
    expect((value['type'], value['value']), ('StateError', 'no balance'));
    expect('${value['stacktrace']}', contains('shop/pay.dart'));
  });

  test('the error another one was made from is its cause', () {
    const refused = SocketException('Connection refused', osError: OSError('Connection refused', 111));
    final values = exceptionValues(ClientError(refused), null);
    expect([for (final v in values) v['type']], ['SocketException', 'ClientError']);
    expect(errorDetails(ClientError(refused)), {'error.errno': 111});
    expect(exceptionValues(ClientError('a text'), null), hasLength(1));
  });

  test('an error as a field keeps its cause and its details, without the paths of the machine', () {
    final stack = StackTrace.fromString('#0      pay (file:///builds/someone/shop/lib/pay.dart:10:5)');
    final field = redact({'error': AsyncError(ClientError(const OSError('refused', 111)), stack)}, Policy())! as Map;
    final error = field['error']! as Map;
    expect(error['name'], 'ClientError');
    expect(error['stack'], '#0      pay (pay.dart:10:5)');
    expect((error['cause']! as Map)['name'], 'OSError');
  });

  test('an error that breaks on every read still goes, and one that is its own cause does not loop', () {
    expect(last(Broken())['type'], 'Broken');
    expect(errorDetails(Broken()), isEmpty);
    final loop = _Loop();
    expect(exceptionValues(loop, null), hasLength(1));
    expect(errorDetails(loop), isEmpty);
    expect('${redact({'error': loop}, Policy())}', contains('[circular]'));
  });
}

class _Loop implements Exception {
  Object get cause => this;
  List<Object> get errors => [this, this];

  @override
  String toString() => 'loop';
}

class _Detailed implements Exception {
  String get details => 'Ana Souza';

  @override
  String toString() => 'payment refused for $details';
}
