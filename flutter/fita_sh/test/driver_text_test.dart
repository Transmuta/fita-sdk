// The password of a connection address and the row a database quotes, by each door a text goes out. The sentences are
// in contract/driver_text.json, and what only a Dart driver writes, in errors_test.dart.

import 'dart:io';

import 'package:fita_sh/src/client.dart';
import 'package:fita_sh/src/driver_text.dart';
import 'package:fita_sh/src/options.dart';
import 'package:fita_sh/src/redact.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';

const _text = 'failed at postgres://shop:password@db.example:5432/shop: Key (email)=(ana@example.com) already exists.';
const _clean = 'failed at postgres://shop:[redacted]@db.example:5432/shop: Key (email)=([redacted]) already exists.';

class _Failed implements Exception {
  _Failed([this.cause]);

  final Object? cause;

  @override
  String toString() => _text;
}

void main() {
  late Client c;
  late FakeTransport net;
  late Directory dir;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('fita_test');
    net = FakeTransport();
    c = Client(device: FakeDevice(dir), transport: net);
    await c.init(
      'fita_br_pub_test1234567890',
      // no option lets it through
      const FitaOptions(
        host: 'http://127.0.0.1:9',
        env: 'production',
        release: '9.1',
        redact: FitaRedact(allow: ['password'], patterns: false),
      ),
    );
  });

  tearDown(() async {
    await c.close(Duration.zero);
    await deleteFolder(dir);
  });

  Future<void> sent() async {
    expect(await c.flush(const Duration(seconds: 5)), isTrue);
    expect(net.sent, isNotEmpty);
    for (final s in net.sent) {
      expect(s.body, isNot(anyOf(contains(':password@'), contains('ana@example.com'))));
    }
  }

  test('a log, its fields and their names', () async {
    c
      ..log('info', _text, {
        'note': _text,
        'all': [
          {'deep': _text},
        ],
        _text: 1,
      })
      ..track('saved', {'note': _text});
    await sent();
    final log = net.items('/v1/logs').single;
    expect(log, allOf(containsPair('message', _clean), containsPair('note', _clean), contains(_clean)));
    expect(log['all'], [
      {'deep': _clean},
    ]);
  });

  test('an error, its cause and its fields, and an error in a log', () async {
    c
      ..captureError(_Failed(_Failed()), null, {'note': _text})
      ..log('error', 'not saved', {'error': _Failed(_Failed())});
    await sent();
    final event = net.errors.single;
    final values = (event['exception']! as Map<String, Object?>)['values']! as List<Object?>;
    expect([for (final v in values.cast<Map<String, Object?>>()) v['value']], [_clean, _clean]);
    expect(event['extra'], containsPair('note', _clean));
    final error = net.items('/v1/logs').single['error']! as Map<String, Object?>;
    expect(error['message'], _clean);
    expect(error['cause'], containsPair('message', _clean));
  });

  test("what the contract's cases do not have", () {
    final far = 'é' * 98;
    final cases = {
      // a sentence that ends before its value
      'Truncated incorrect ': null,
      'invalid input syntax for x': null,
      'value ': null,
      'near "': null,
      r'Key (a, b)=(': null,
      'malformed record literal: "(ana"': 'malformed record literal: "[redacted]"',
      "Truncated incorrect value: 'ana' for column 'x'": "Truncated incorrect value: '[redacted]' for column 'x'",
      r'Chave (a)=(ana) existe\nb (c)': r'Chave (a)=([redacted]) existe\nb (c)',
      r'E("x\nparams: ana")': r'E("x\nparams: [redacted]',
      // a statement up to the last dash, and a backslash that escapes nothing
      "SELECT 'ana' - 'b c' - 'x y'": "SELECT '[redacted]' - '[redacted]' - 'x y'",
      r"select 'a\-b' - x": "select '[redacted]' - x",
      "select 'a'é' - x": "select '[redacted]' - x",
      'invalid URL escape "a", SQL: "b@c"': 'invalid URL escape "[redacted]"',
      // a sentence with no sign that a value starts
      'it started at position 7 in SQL select ana': 'it started at position 7 in SQL [redacted]',
      "update   set x = 'ana' - z": "update   set x = '[redacted]' - z",
      "[HY000] [SELECT 'ana']": "[HY000] [SELECT '[redacted]']",
      // where a repeated statement ends
      r"[SQL: select 1]\n'x y'": r"[SQL: select [redacted]]\n'x y'",
      // a text that was cut in the value: the bracket may be of it
      "SQL [select 'ana]; b…": "SQL [select '[redacted]",
      // how far the `set` is, and the spaces before a statement
      ":\nupdate ${'é' * 300} set x='ana'": ":\nupdate ${'é' * 300} set x='[redacted]'",
      ":\nupdate ${'é' * 301} set x='ana'": null,
      ":\nupdate a\nb set x='ana'": null,
      ":\n${' ' * 20}select 'ana'": ":\n${' ' * 20}select '[redacted]'",
      ":\n${' ' * 21}select 'ana'": null,
      // a password with spaces: on the same line, near, and with no quote before the `@`
      'a://b:c d\ne@f': null,
      "a://b:c 'd@e": null,
      'a://b:c $far@e': 'a://b:[redacted]@e',
      'a://b:c é$far@e': null,
      // the columns of a key, far from its value and on another line
      'Key (${'a, ' * 300}b)=(ana) x': 'Key (${'a, ' * 300}b)=([redacted]) x',
      'Key (a\nb)=(ana) x': null,
      'Key (a)=(ana) already exists.\nf(x)=(2)': 'Key (a)=([redacted]) already exists.\nf(x)=(2)',
      // a statement with no end
      "[SQL: select 'ana'": "[SQL: select '[redacted]'",
      // a text inside another
      r'column \"ana@x\" does not exist': r'column \"[redacted]\" does not exist',
      r'C:\nDETAIL:  ana\nHINT:  x': r'C:\nDETAIL:  [redacted]\nHINT:  x',
    };
    for (final MapEntry(key: text, value: expected) in cases.entries) {
      expect(redactText(text, Policy()), expected ?? text, reason: text);
      expect(redactText(expected ?? text, Policy()), expected ?? text, reason: 'again: $text');
    }
    // a statement that starts in the value of another is not one
    expect(redactText("[SQL: 'a]\n[SQL: b' 'c'", Policy()), "[SQL: '[redacted]' 'c'");
    // the search for fields would hide this one too, for its `token:`
    expect(hideDriverText('unrecognized token: "\'ana"'), 'unrecognized token: "[redacted]"');
  });

  test('the search reads the text once, whatever is repeated in it', () {
    const texts = {
      'a://b:c@': 4000,
      " near '": 4500,
      'near "a': 4600,
      'Failing row contains (a) ': 1300,
      'invalid input syntax for x: "a"\n': 1000,
      '\nLINE 1: )=([redacted]': 1400,
      r'\nDETAIL:  x': 2700,
      ')=(': 10000,
      '\n (a)=()': 4000,
      'column "a': 3600,
      'column "a" does not exist': 1300,
      'a://b:c ': 4000,
      ':\ncreate user a ': 2000,
      ' update a set b=': 2000,
      ':\nwith a': 3500,
      r'select $a': 3500,
      "[SQL: 'a": 3500,
      '` invocation': 2700,
    };
    for (final MapEntry(key: piece, value: times) in texts.entries) {
      final text = piece * times;
      expect(bestTime(200, () => redactText(text, Policy())), lessThan(200), reason: piece);
    }
  });

  // the ones of `\\s`, and what isn't one
  test('a secret beside a space of any script', () {
    final wide = [
      0x09, 0x0B, 0x0C, 0xA0, 0x1680, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF, //
      for (var c = 0x2000; c <= 0x200A; c++) c,
    ];
    for (final s in wide.map(String.fromCharCode)) {
      final texts = {
        'x${s}token=abc${s}def': 'x${s}token=[redacted]${s}def',
        '{password:${s}s3}': '{password:[redacted]}',
        'x${s}Bearer abcdef123456${s}y': 'x${s}Bearer [redacted]${s}y',
        'a://b:c@d${s}e': 'a://b:[redacted]@d${s}e',
        'a://b:c${s}d@e': 'a://b:[redacted]@e',
        ':\nupdate${s}a${s}set${s}b$s= 7': ':\nupdate${s}a${s}set${s}b$s= [redacted]',
      };
      for (final MapEntry(key: text, value: expected) in texts.entries) {
        expect(redactText(text, Policy()), expected);
      }
    }
    for (final c in [0x1C, 0x1F, 0x85, 0x200B, 0x2060].map(String.fromCharCode)) {
      expect(redactText('token=abc${c}def x', Policy()), 'token=[redacted] x');
    }
  });
}
