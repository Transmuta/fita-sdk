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
      ":\nupdate a\nb set x='ana'": ":\nupdate a\nb set x='[redacted]'",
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
      'insert({sql: ': 1500,
      'Drift: Sent a with args [': 1500,
      '[sqflite-1] a [': 3000,
    };
    const limits = {'part': 4, 'max_ratio': 8, 'tries': 5, 'max_ms': 5000};
    double growth(void Function(String) run, String piece, int times) => growthOf(run, [
      [piece, times],
    ], limits);
    for (final MapEntry(key: piece, value: times) in texts.entries) {
      expect(growth((text) => redactText(text, Policy()), piece, times), lessThanOrEqualTo(8), reason: piece);
    }
    // the measure sees a rule that is quadratic: each `ab` looks for an end that is not there
    expect(growth((text) => text.replaceAll(RegExp('ab[^z]*z'), ''), 'ab', 4000), greaterThan(8));
    expect(growth((text) => text.split('ab'), 'ab', 4000), lessThanOrEqualTo(8));
  });

  // an unusual one is part of a parameter's value: nobody knows which side of it the secret is on
  test('a secret beside a space of any script', () {
    final wide = [
      0x09, 0x0B, 0x0C, 0x85, 0xA0, 0x1680, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF, //
      for (var c = 0x2000; c <= 0x200A; c++) c,
    ];
    for (final s in wide.map(String.fromCharCode)) {
      final texts = {
        'x${s}token=abc${s}def': 'x${s}token=[redacted]${s == '\t' ? '\tdef' : ''}',
        '{password$s: s3}': '{password$s: [redacted]}',
        '{password:${s}s3}': '{password:$s[redacted]}',
        'x${s}Bearer${s}abcdef123456${s}y': 'x${s}Bearer$s[redacted]${s}y',
        'a://b:c@d${s}e': 'a://b:[redacted]@d${s}e',
        'a://b:c${s}d@e': 'a://b:[redacted]@e',
        // what no language's `\\s` but a few has
        if (s != '\u0085') ':\nupdate${s}a${s}set${s}b$s= 7': ':\nupdate${s}a${s}set${s}b$s= [redacted]',
      };
      for (final MapEntry(key: text, value: expected) in texts.entries) {
        expect(redactText(text, Policy()), expected);
      }
    }
    for (final c in [0x1C, 0x1F, 0x200B, 0x2060].map(String.fromCharCode)) {
      expect(redactText('token=abc${c}def x', Policy()), 'token=[redacted] x');
    }
  });

  // the real lines of sqflite 2.4 and drift 2.36: a value has no quotes, and may have any of the signs around it
  test('the queries sqflite and drift print', () {
    const nasty = 'ana o\'x "y" ] z\nbia, 5 } w';
    const insert = 'INSERT INTO u (email, age) VALUES (?, ?)';
    const texts = {
      'insert(insert:({db: 1, sql: $insert, arguments: [$nasty, 41], result: 1, sw: 0:00:00.011388}))':
          'insert(insert:({db: 1, sql: $insert, arguments: [[redacted]], result: 1, sw: 0:00:00.011388}))',
      "query(query:({db: 1, txn: 2, sql: select * from u where a = 'ana' and b = 41, result: [], sw: 0:00:00.001982}))":
          "query(query:({db: 1, txn: 2, sql: select * from u where a = '[redacted]' and b = [redacted], result: [], "
          'sw: 0:00:00.001982}))',
      'query(query:({db: 1, sql: SELECT * FROM u, result: [{id: 1, email: ana}], sw: 0:00:00.001982}))':
          'query(query:({db: 1, sql: SELECT * FROM u, result: [[redacted]], sw: 0:00:00.001982}))',
      'query(query:({db: 1, sql: SELECT * FROM u, arguments: [], result: [{id: 1, email: ana}], sw: 0:00:00.001982}))':
          'query(query:({db: 1, sql: SELECT * FROM u, arguments: [], result: [[redacted]], sw: 0:00:00.001982}))',
      '  insert({sql: $insert, arguments: [$nasty, 41], result: 3})':
          '  insert({sql: $insert, arguments: [[redacted]], result: 3})',
      '  insert({sql: $insert, arguments: [$nasty, result: 41': '  insert({sql: $insert, arguments: [[redacted]',
      'invoke:({method: insert, arguments: {sql: $insert, arguments: [$nasty], id: 2}, result: 1, sw: 0:00:00.000585})':
          'invoke:({method: insert, arguments: {sql: $insert, arguments: [[redacted]], id: 2}, result: 1, sw: 0:00:00.000585})',
      'invoke:({method: batch, arguments: {operations: [{method: insert, sql: $insert, arguments: [$nasty, 41]}, {method: up':
          'invoke:({method: batch, arguments: {operations: [{method: insert, sql: $insert, arguments: [[redacted]',
      '[sqflite-3] $insert [$nasty, 41]': '[sqflite-3] $insert [[redacted]]',
      "[sqflite-3] DELETE FROM u WHERE email = 'ana [x'": "[sqflite-3] DELETE FROM u WHERE email = '[redacted]'",
      'Drift: Sent $insert with args [$nasty, 41]': 'Drift: Sent $insert with args [[redacted]]',
      // drift cuts what it prints at each line
      'Drift: Sent $insert with args [ana ] b': 'Drift: Sent $insert with args [[redacted]',
      "Drift: Sent UPDATE u SET age = 41 WHERE email = 'a with args [x' with args [7]":
          "Drift: Sent UPDATE u SET age = [redacted] WHERE email = '[redacted]' with args [[redacted]]",
      'Drift: Executing BatchedStatements([$insert], [ArgumentsForBatchedStatement(0, [$nasty])]) in a batch':
          'Drift: Executing BatchedStatements([$insert], [ArgumentsForBatchedStatement([redacted])]) in a batch',
      "Drift: Executing BatchedStatements([DELETE FROM u WHERE a = 'ana'], []) in a batch":
          "Drift: Executing BatchedStatements([DELETE FROM u WHERE a = '[redacted]'], []) in a batch",
    };
    for (final MapEntry(key: text, value: expected) in texts.entries) {
      expect(redactText(text, Policy()), expected);
      expect(redactText(expected, Policy()), expected);
    }
    const same = [
      'openDatabase:({path: :memory:, options: {readOnly: false, singleInstance: false}, sw: 0:00:00.026062})',
      'execute(execute:({db: 1, sql: BEGIN IMMEDIATE, result: {transactionId: 1}, sw: 0:00:00.001383}))',
      'invoke:({method: execute, arguments: {sql: COMMIT, id: 2, transactionId: 1}, sw: 0:00:00.000322})',
      '[sqflite-3] Opening database {path: :memory:, id: 3, readOnly: false}',
      '[sqflite-3] Inserted id 1',
      '[sqflite-3] Found 12 rows',
      'Drift: Sent BEGIN IMMEDIATE with args []',
      'Drift: Sent create table u (id integer primary key) with args []',
    ];
    for (final text in same) {
      expect(redactText(text, Policy()), text);
    }
  });

  test('what an app logs stays', () {
    const texts = [
      'GET /orders/41 200 in 12ms',
      '(1.2ms) painted 3 of 5 cards',
      '[2026-12-28 10:00:00] opened the cart with 3 items',
      '-- 3 items --',
      '\x1B[32mready\x1B[0m in 41 ms',
      'select a size and add 2 to the cart',
      'update available: 1.4.2 -> 1.5.0',
      'Sent 3 messages with args [a, 1]',
      'sync took 41ms: {"pages": 3, "items": [1, 2]}',
      "failed to open 'cart.db' (3 tries)",
      'with 2 items from the cart, delete 1',
      'parameters: 3',
    ];
    for (final text in texts) {
      expect(redactText(text, Policy()), text);
      expect((redactItem('log', {'message': text, 'logger': 'app.cart'}, Policy()) as Map)['message'], text);
    }
  });

  test('what comes first is read first', () {
    const texts = {
      // the query is the value that the sentence repeats, and the sentence, the one of the query
      "invalid input syntax for type integer: \"Query: select 'ana\" x":
          'invalid input syntax for type integer: "[redacted]',
      "Query: select a from t where b = 'near \"x' and c = 7": "Query: select a from t where b = '[redacted]",
      "failingDocumentId: 7, Query: select a from t where b = 'ana'":
          "failingDocumentId: [redacted], Query: select a from t where b = '[redacted]'",
      "'ana' does not appear to be an IPv4 or IPv6 network\nQuery: select 'bia'":
          "'[redacted]' does not appear to be an IPv4 or IPv6 network\nQuery: select '[redacted]'",
      // the number of a line of Postgres is hidden with the statement before it
      'with x as (select 1) syntax error at end of input\nLINE 1: SELECT ana':
          'with x as (select [redacted]) syntax error at end of input\nLINE [redacted]: [redacted]',
      // Hibernate, new and old, and EF Core, which may hide its values itself
      "Slow query took 12 milliseconds [select a from t where b = 'ana']":
          "Slow query took 12 milliseconds [select a from t where b = '[redacted]']",
      "SlowQuery: 12 milliseconds. SQL: 'select a from t where b = 7'":
          "SlowQuery: 12 milliseconds. SQL: 'select a from t where b = [redacted]'",
      "[Parameters=[@a='?' (Size = 4) (DbType = String), @b='?']":
          "[Parameters=[@a='?' (Size = 4) (DbType = String), @b='?']",
      "[Parameters=[@a='?' (DbType, @b='ana'": '[Parameters=[[redacted]',
      "[Parameters=[@a='x], CommandType='y'], CommandType='Text'": "[Parameters=[[redacted]], CommandType='Text'",
      // a list with no quotes, after its name and a query with marks
      'Query: select a from t where b = ? args: [ana, 41]': 'Query: select a from t where b = ? args: [[redacted]]',
      'Query: select a from t where b = :b bindArgs => [ana]':
          'Query: select a from t where b = :b bindArgs => [[redacted]]',
      'Query: select xargs [ana] from t where b = c': 'Query: select xargs [ana] from t where b = c',
      // an object: each query on its own, and the parameters alone are not one
      "{\"sql\": \"select 'ana\", \"params\": [\"bia\"], \"n\": 'x'}":
          "{\"sql\": \"select '[redacted]\", \"params\": [[redacted]], \"n\": 'x'}",
      '{"params": ["bia"], "n": 1}': '{"params": ["bia"], "n": 1}',
      "select a from t x, (values ('ana', 7)) b": "select a from t x, (values ('[redacted]', [redacted])) b",
    };
    for (final MapEntry(key: text, value: expected) in texts.entries) {
      expect(redactText(text, Policy()), expected);
      expect(redactText(expected, Policy()), expected);
    }
  });

  // in a statement, a group of digits in the middle of a token is a number: hidden alone, the rest would go out
  test('a token in a statement', () {
    const jwt = 'eyJhbGci-4932-OiJI.eyJzdWIi-4932-OiJ1.c2ln-4932-bmF0';
    const known = (mysql: false, query: true, gorm: false);
    for (final (secret, hidden) in [('Bearer 8Sabcd-4932-joRpTi', 'Bearer [redacted]'), (jwt, '[redacted]')]) {
      final texts = {
        'select * from t where a = $secret and b = 1': 'select * from t where a = $hidden and b = [redacted]',
        'insert into t (a) values ($secret) - failed': 'insert into t (a) values ($hidden) - failed',
      };
      for (final MapEntry(key: text, value: expected) in texts.entries) {
        expect(redactText(text, Policy()), expected);
        expect(redactText(text, Policy(), known), expected);
      }
      final log = redactItem('log', {'sql': 'select ?', 'where': 'a = $secret and b = 1'}, Policy()) as Map;
      expect(log['where'], startsWith('a = $hidden and'));
    }
    expect(redactText('updaet $jwt set a = 1', Policy(), known), 'updaet [redacted] set a = [redacted]');
  });

  test('a secret by its name in a statement, and a long word after one', () {
    const texts = {
      'select * from t where api_key="8S-4932-joRp" and b = 1':
          'select * from t where api_key="[redacted]" and b = [redacted]',
      'select * from t where password={8S-4932-joRp} and b = 1':
          'select * from t where password=[redacted] and b = [redacted]',
      'select * from t where token=1.5 and secret = 7 and b = 1':
          'select * from t where token=[redacted] and secret = [redacted] and b = [redacted]',
      'select * from t where token=ana7 and b = 1': 'select * from t where token=[redacted] and b = [redacted]',
      'select * from t where token = coração-9 and b = 1':
          'select * from t where token = [redacted] and b = [redacted]',
      'select * from t where secret = /9 and b = 1': 'select * from t where secret = [redacted] and b = [redacted]',
      'select * from t where token = abc and b = 1': 'select * from t where token = abc and b = [redacted]',
      'select * from t where token = nextval7(1) and b = 1':
          'select * from t where token = nextval7([redacted]) and b = [redacted]',
      'select * from t where max_tokens = 9-1 and b = 1':
          'select * from t where max_tokens = [redacted] and b = [redacted]',
      'token: 8S-4932-joRpab7x and more': 'token: [redacted] and more',
      'token: 8S-4932-joRpab7x(1)': 'token: 8S-4932-joRpab7x(1)',
      'token: 1234567890123456': 'token: 1234567890123456',
      'token := 8S-4932-joRpab7x': 'token := 8S-4932-joRpab7x',
      'token => 8S-4932-joRpab7x': 'token => 8S-4932-joRpab7x',
      '"token": 8S-4932-joRp': '"token": [redacted]',
      'secret:\n8S-4932-joRpab7x': 'secret:\n8S-4932-joRpab7x',
      'Bearer \\u001b[32m8S-4932-joRp': 'Bearer \\u001b[32m[redacted]',
      '\\e[0mBearer 8S-4932-joRp': '\\e[0mBearer [redacted]',
      '\u001b[xmBearer 8S-4932-joRp': '\u001b[xmBearer 8S-4932-joRp',
      'Bearer \u001b[1;2 8S-4932-joRp': 'Bearer \u001b[1;2 8S-4932-joRp',
    };
    for (final MapEntry(key: text, value: expected) in texts.entries) {
      expect(redactText(text, Policy()), expected);
    }
    const text = 'select a from t where pin = 8S-4932-joRp';
    expect(redactText(text, Policy(fields: ['pin'])), 'select a from t where pin = [redacted]');
  });

  test('the words between the first one and the table, and what is almost a whole statement', () {
    const texts = {
      "update ignore set name = 'ana'": "update ignore set name = '[redacted]'",
      "update or ignore or people set name = 'ana'": "update or ignore or people set name = '[redacted]'",
      "update low_priority ignore only people set name = 'ana'":
          "update low_priority ignore only people set name = '[redacted]'",
      'update or abort the job 7': 'update or abort the job 7',
      "update people p left outer join shops s using (id) set p.name = 'ana'":
          "update people p left outer join shops s using (id) set p.name = '[redacted]'",
      "update people p join shops s on s.id = p.id\nset p.name = 'ana'":
          "update people p join shops s on s.id = p.id\nset p.name = '[redacted]'",
      'update people join the list 7': 'update people join the list 7',
      "delete quick quick quick from only where name = 'ana'":
          "delete quick quick quick from only where name = '[redacted]'",
      "delete ignore people where name = 'ana'": "delete ignore people where name = 'ana'",
      "delete low_priority from only people using x where a = 'ana'":
          "delete low_priority from only people using x where a = '[redacted]'",
      "replace delayed low_priority into people values ('ana')":
          "replace delayed low_priority into people values ('ana')",
      "replace delayed people ('ana')": "replace delayed people ('ana')",
      "insert into people as \"the_people\" (name) values ('ana')":
          "insert into people as \"the_people\" (name) values ('[redacted]')",
      "insert into people as select 'ana'": "insert into people as select 'ana'",
      'insert into people as the list 7': 'insert into people as the list 7',
      "merge into people p using ( values ('ana')) s on 1 = 1":
          "merge into people p using ( values ('[redacted]')) s on [redacted] = [redacted]",
      'merge into people using (the list 7)': 'merge into people using (the list 7)',
      "merge into people using shops for 'ana'": "merge into people using shops for 'ana'",
      "merge into people using shops s on 'ana'": "merge into people using shops s on 'ana'",
      "merge into people using shops s on\na = 'ana'": "merge into people using shops s on\na = 'ana'",
      'merge into people with 7': 'merge into people with 7',
      'update ignore \\`people\\` set name = "ana"': 'update ignore \\`people\\` set name = "[redacted]"',
      'update `people` set name = "ana"': 'update `people` set name = "[redacted]"',
      "delete from only people - 'ana' - failed": "delete from only people - 'ana' - failed",
      "delete ignore from only people p where a = 'ana' - failed":
          "delete ignore from only people p where a = '[redacted]' - failed",
      "replace low_priority into people set a = 'ana' - failed":
          "replace low_priority into people set a = '[redacted]' - failed",
    };
    for (final MapEntry(key: text, value: expected) in texts.entries) {
      expect(redactText(text, Policy()), expected);
    }
  });

  test('the shapes of a statement', () {
    const texts = {
      'update t set b plan set a = 7 - failed': 'update t set b plan set a = [redacted] - failed',
      "create user a identified by 'ana' - failed": "create user a identified by '[redacted]' - failed",
      "create user a with a long name password 'ana' - failed":
          "create user a with a long name password '[redacted]' - failed",
      'with x (a, b) as (select 7) select a from x - failed':
          'with x (a, b) as (select [redacted]) select a from x - failed',
      "with x as not materialized (select 'ana') select a from x - failed":
          "with x as not materialized (select '[redacted]') select a from x - failed",
      "with x as materialized (select 'ana') select a from x - failed":
          "with x as materialized (select '[redacted]') select a from x - failed",
      "do json_x('ana') - failed": "do json_x('[redacted]') - failed",
      "call shop.charge('ana', 41) - failed": "call shop.charge('[redacted]', [redacted]) - failed",
      'call me (maybe) - failed': 'call me (maybe) - failed',
      "do sleep('ana') - failed": "do sleep('[redacted]') - failed",
      'select a from t limit 7 - failed': 'select a from t limit [redacted] - failed',
      'select a from t order by a limit 7 offset 5 - failed':
          'select a from t order by a limit [redacted] offset [redacted] - failed',
      'select a from t left join u on a = 7 - failed': 'select a from t left join u on a = [redacted] - failed',
      "select a from t natural left outer join u where a = 'ana' - failed":
          "select a from t natural left outer join u where a = '[redacted]' - failed",
      "select a from t where a is not null and b = 'ana' - failed":
          "select a from t where a is not null and b = '[redacted]' - failed",
      "select a from t where b not in ('ana') - failed": "select a from t where b not in ('[redacted]') - failed",
      "select (select 'ana') - failed": "select (select '[redacted]') - failed",
      "delete from t where a not like 'ana' - failed": "delete from t where a not like '[redacted]' - failed",
      "/* web */ select a from t where b = 'ana' /* x": "/* web */ select a from t where b = '[redacted]' /* x",
      'ER_DUP_ENTRY [SQL: select "ana"]': 'ER_DUP_ENTRY [SQL: select "[redacted]"]',
      'ORA-00001: x [SQL: select "ana"]': 'ORA-00001: x [SQL: select "ana"]',
      'ER_x [SQL: select "ana"]': 'ER_x [SQL: select "ana"]',
      "{ __knexQueryUid: 'aB', sql: `select a from t where b = 'ana'` }":
          "{ __knexQueryUid: 'aB', sql: `select a from t where b = '[redacted]'` }",
      "{\\\"__knexQueryUid\\\":\\\"aB\\\",\\\"sql\\\":\\\"select a from t where b = 'ana'\\\"}":
          "{\\\"__knexQueryUid\\\":\\\"aB\\\",\\\"sql\\\":\\\"select a from t where b = '[redacted]'\\\"}",
      "select a[1:3] from t where b = 'ana' - failed":
          "select a[[redacted]:[redacted]] from t where b = '[redacted]' - failed",
      'select \$tag\$ana\$tag\$ - failed': 'select [redacted] - failed',
      "select \$a from t where b = 'ana' - failed": "select \$a from t where b = '[redacted]' - failed",
      "select 'x', \$1 - failed": "select '[redacted]', \$1 - failed",
      'mysql {"sql":"select \\"a\\\\\\"na\\" x from t"}': 'mysql {"sql":"select \\"[redacted]\\" x from t"}',
      "select a from t \\nwhere b = 'ana'\\n - failed": "select a from t \\nwhere b = '[redacted]'\\n - failed",
      "\\u001b[1mselect a from t where b = 'ana'\\u001b[0m": "select a from t where b = '[redacted]'",
      'Query: select a from t where b = ? args: [ana, [redacted], 41]':
          'Query: select a from t where b = ? args: [[redacted]]',
      "x b'ana' does not appear to be an IPv4 or IPv6 network":
          "x b'[redacted]' does not appear to be an IPv4 or IPv6 network",
      "xb'ana' does not appear to be an IPv4 or IPv6 network": "xb'ana' does not appear to be an IPv4 or IPv6 network",
      "select a from t where b = 'near \"x' and near \"y\": syntax error - near \"b\": syntax error":
          "select a from t where b = '[redacted]",
    };
    for (final MapEntry(key: text, value: expected) in texts.entries) {
      expect(redactText(text, Policy()), expected);
    }
  });

  test('the name of a logger never hides less', () {
    const known = (mysql: false, query: true, gorm: false);
    const texts = {
      "[db] select * from t where a = 'ana'": "[[redacted]] select * from t where a = '[redacted]'",
      "[2026-12-28 10:00:00] insert into t (a) values ('ana')": "[[redacted]] insert into t (a) values ('[redacted]')",
      "[1] Query: select * from t where a in ('ana')": "[1] Query: select * from t where a in ('[redacted]')",
      "('ana', 41)": '([redacted])',
      "Row ('ana', 41)": 'Row ([redacted])',
    };
    for (final MapEntry(key: text, value: expected) in texts.entries) {
      expect(redactText(text, Policy(), known), expected);
      expect(redactText(expected, Policy(), known), expected);
    }
    // GORM's structured logger, which writes the values between double quotes
    const trace = {'duration': '0.1ms', 'rows': 0, 'sql': 'select * from p where a = "ana"'};
    for (final logger in ['gorm', 'app']) {
      final item = redactItem('log', {'logger': logger, 'trace': trace}, Policy()) as Map;
      expect((item['trace'] as Map)['sql'], 'select * from p where a = "[redacted]"');
    }
  });
}
