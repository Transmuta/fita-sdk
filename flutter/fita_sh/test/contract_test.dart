// The contract shared by every SDK, read from the files in contract/ at the root of the repository, not from a
// copy. flags.json is left out: it is the flag decision on the server, with the rules in memory; in the app, Fita
// is the one that decides, and the SDK only reads the answer (POST /v1/flags).
//
// Outside the repository (in the package downloaded from pub.dev), the folder does not exist and the test is
// skipped; with FITA_CONTRACT=required (the CI), its absence is an error.

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:fita_sh/src/burst.dart';
import 'package:fita_sh/src/client.dart' show Client, sdkInfo;
import 'package:fita_sh/src/error_details.dart' as errors;
import 'package:fita_sh/src/errors.dart' as errors;
import 'package:fita_sh/src/ignore.dart';
import 'package:fita_sh/src/keys.dart';
import 'package:fita_sh/src/log_line.dart';
import 'package:fita_sh/src/object_text.dart';
import 'package:fita_sh/src/options.dart';
import 'package:fita_sh/src/person.dart';
import 'package:fita_sh/src/query_log.dart';
import 'package:fita_sh/src/redact.dart';
import 'package:fita_sh/src/text.dart';
import 'package:fita_sh/src/transport.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';

Map<String, Object?>? _load(String name) {
  final file = File('../../contract/$name');
  if (!file.existsSync()) {
    if (Platform.environment['FITA_CONTRACT'] == 'required') fail('no ${file.path}, and FITA_CONTRACT=required');
    return null;
  }
  return jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
}

List<Map<String, Object?>> _list(Map<String, Object?> m, String key) => [
  for (final i in (m[key] as List<Object?>? ?? const [])) i! as Map<String, Object?>,
];

// the halves of characters in the JSON, written as an escape or loose in the text already read
List<String> _halves(String json) {
  final out = <String>[];
  void walk(Object? v) {
    if (v is String) {
      for (final rune in v.runes) {
        if (rune >= 0xd800 && rune <= 0xdfff) out.add(v);
      }
    } else if (v is Map) {
      v.forEach((k, x) {
        walk(k);
        walk(x);
      });
    } else if (v is List) {
      v.forEach(walk);
    }
  }

  walk(jsonDecode(json));
  return out;
}

// the texts built to hang a search: the time grows with the text, and no faster
void _expectCost(List<Map<String, Object?>> texts, Map<String, Object?> file, Policy policy) {
  final limits = file['cost_growth']! as Map<String, Object?>;
  final slow = <String>[];
  for (final k in texts) {
    final input = k['input']! as List<Object?>;
    expect(redactText(build(input), policy) == build(k['expected']! as List<Object?>), isTrue, reason: '${k['name']}');
    final ratio = growthOf((text) => redactText(text, policy), input, limits);
    if (ratio > (limits['max_ratio']! as num)) slow.add('${k['name']}: $ratio times');
  }
  expect(slow, isEmpty);
}

// the policy from the `options` of a case in redact.json
Policy _policy(Map<String, Object?> options) {
  final fields = options['fields'] as List<Object?>? ?? const [];
  return Policy(
    fields: [...fields.whereType<String>()],
    expressions: [for (final f in fields.whereType<Map<String, Object?>>()) RegExp(f['regex']! as String)],
    allow: [for (final a in options['allow'] as List<Object?>? ?? const []) a! as String],
    patterns: options['patterns'] != false,
  );
}

// an app error with the cause in the `cause` field, as is the custom in Dart
class _Chained implements Exception {
  _Chained(this.message, this.cause);

  final String message;
  final Object? cause;

  @override
  String toString() => message;
}

/// An error with whatever fields the contract says, as a driver's.
class _Fields implements Exception {
  _Fields(this._fields, [this._message = 'x']);

  final Map<String, Object?> _fields;
  final String _message;

  @override
  String toString() => _message;

  @override
  Object? noSuchMethod(Invocation invocation) {
    for (final MapEntry(key: name, :value) in _fields.entries) {
      if (invocation.memberName == Symbol(name)) return value;
    }
    return super.noSuchMethod(invocation);
  }
}

/// A Fita that takes its time to answer, and counts how many requests it had at once.
class _Slow extends FakeTransport {
  _Slow(this._answer);

  final Duration _answer;
  int _now = 0;
  int most = 0;
  int arrived = 0;

  @override
  Future<SendResult> send(String url, Map<String, String> headers, List<int> body) async {
    if (!url.endsWith('/envelope/')) return SendResult.sent;
    most = max(most, ++_now);
    await Future<void>.delayed(_answer);
    _now--;
    arrived++;
    return SendResult.sent;
  }
}

void main() {
  var cases = 0;
  void expectJson(Object? got, Object? want, String what) {
    cases++;
    expect(deepEquals(got, want), isTrue, reason: '$what: expected ${jsonEncode(want)}, got ${jsonEncode(got)}');
  }

  test('browser.json: the span id in the traceparent carries the device\'s mark', () async {
    final file = _load('browser.json');
    if (file == null) return markTestSkipped('no contract/ folder');
    final mark = file['span_id_prefix']! as String;
    final c = Client(device: FakeDevice(null), transport: FakeTransport());
    expect(
      await c.init(
        'fita_br_pub_test1234567890',
        const FitaOptions(host: 'http://127.0.0.1:9', tracePropagationTargets: ['api.shop.example']),
      ),
      isTrue,
    );
    final ids = <String>{};
    for (var i = 0; i < 20; i++) {
      final header = c.traceparent(Uri.parse('https://api.shop.example/orders'))!;
      expect(header, matches(RegExp('^00-[0-9a-f]{32}-$mark[0-9a-f]{8}-01\$')));
      ids.add(header.split('-')[2]);
    }
    expect(ids, hasLength(20), reason: 'the rest of the id is random');
    await c.close(Duration.zero);
  });

  test('redact.json', () {
    final c = _load('redact.json');
    if (c == null) return markTestSkipped('no contract/ folder');
    expect(c['redacted'], redacted);
    // version 2: its cases take the place of the ones it replaces
    final v2 = c['v2']! as Map<String, Object?>;
    final replaced = v2['replaces']! as List<Object?>;
    List<Map<String, Object?>> both(String key) => [
      for (final k in _list(c, key))
        if (!replaced.contains(k['name'])) k,
      ..._list(v2, key),
    ];
    expect(_list(v2, 'fields').length, greaterThanOrEqualTo(9));
    for (final k in _list(c, 'text')) {
      final policy = Policy(patterns: k['patterns'] == true);
      expectJson(redactText(k['input']! as String, policy), k['expected'], 'text: ${k['name']}');
    }
    for (final k in _list(v2, 'text')) {
      final policy = _policy(k['options'] as Map<String, Object?>? ?? const {});
      expectJson(redactText(k['input']! as String, policy), k['expected'], 'text, version 2: ${k['name']}');
    }
    final objects = both('objects');
    expect(objects.length, greaterThanOrEqualTo(46));
    for (final k in objects) {
      final policy = _policy(k['options'] as Map<String, Object?>? ?? const {});
      final clean = redactText(k['input']! as String, policy);
      expectJson(clean, k['expected'], 'object: ${k['name']}');
      expectJson(redactText(clean, policy), clean, 'object, again on the redacted text: ${k['name']}');
    }
    for (final k in both('fields')) {
      final policy = _policy(k['options']! as Map<String, Object?>);
      expectJson(redact(k['input'], policy), k['expected'], 'fields: ${k['name']}');
      expectJson(policy.released, k['released'] ?? const <String>[], 'released: ${k['name']}');
    }
    for (final k in _list(c, 'limits')) {
      expectJson(redact(k['input'], Policy()), k['expected'], 'limits: ${k['name']}');
    }
    final ids = _list(c, 'ids');
    expect(ids.length, greaterThanOrEqualTo(5));
    for (final k in ids) {
      final got = redactItem(k['type']! as String, k['input']! as Map<String, Object?>, Policy());
      expectJson(got, k['expected'], 'ids: ${k['name']}');
    }
  });

  test('redact.json: the time does not grow more than the text', () {
    final c = _load('redact.json');
    if (c == null) return markTestSkipped('no contract/ folder');
    final texts = [..._list(c, 'cost'), ..._list(c, 'objects_cost')];
    expect(texts.length, greaterThanOrEqualTo(20));
    _expectCost(texts, c, Policy());
  });

  test('driver_text.json: the password of an address and the row a database quotes', () {
    final c = _load('driver_text.json');
    if (c == null) return markTestSkipped('no contract/ folder');
    // no option lets them through
    final policy = Policy(patterns: false, allow: ['password']);
    final passwords = _list(c, 'passwords');
    final rows = _list(c, 'rows');
    expect(passwords.length, greaterThanOrEqualTo(17));
    expect(rows.length, greaterThanOrEqualTo(117));
    final statements = _list(c, 'statements');
    expect(statements.length, greaterThanOrEqualTo(96));
    // what says that the list is of a database's texts is a command of MongoDB's, which only a server writes:
    // the rule of command_log.json is not in this SDK (contract/README.md)
    const ofCommands = "a statement after a log of MongoDB's, in a list";
    expect(statements.where((k) => k['name'] == ofCommands), hasLength(1));
    for (final k in [...passwords, ...rows, ...statements.where((k) => k['name'] != ofCommands)]) {
      final expected = k['expected']! as String;
      expect(redactText(k['input']! as String, policy), expected, reason: '${k['name']}');
      expect(redactText(expected, policy), expected, reason: '${k['name']}, again');
    }
    final texts = _list(c, 'cost');
    expect(texts.length, greaterThanOrEqualTo(40));
    _expectCost(texts, c, policy);
  });

  test('driver_text.json: the log of a query, and what the rest of an item says', () {
    final c = _load('driver_text.json');
    if (c == null) return markTestSkipped('no contract/ folder');
    final policy = Policy(patterns: false, allow: ['password']);
    final logs = _list(c, 'query_logs');
    expect(logs.length, greaterThanOrEqualTo(167));
    for (final k in logs) {
      final logger = k['logger'];
      Object? hide(Object? message) => redactItem('log', {'logger': ?logger, 'message': message}, policy)['message'];
      expect(hide(k['input']), k['expected'], reason: '${k['name']}');
      expect(hide(k['expected']), k['expected'], reason: '${k['name']}, again');
      if (logger == null) expect(redactText(k['input']! as String, policy), k['expected'], reason: '${k['name']}');
    }
    final items = _list(c, 'items');
    expect(items.length, greaterThanOrEqualTo(22));
    for (final k in items) {
      final type = k['type']! as String;
      for (final input in [k['input'], k['expected']]) {
        expectJson(redactItem(type, input! as Map<String, Object?>, policy), k['expected'], '${k['name']}');
      }
    }
    final loggers = [for (final name in c['query_loggers']! as List<Object?>) '$name'.toLowerCase()];
    expect(queryLoggers, loggers);
    expect(loggers.where((name) => !isQueryLogger(name) || !isQueryLogger('$name.x')), isEmpty);
    expect(loggers.where((name) => isQueryLogger('${name}x')), isEmpty);
  });

  test('redact.json: the spaces', () {
    final c = _load('redact.json');
    if (c == null) return markTestSkipped('no contract/ folder');
    final spaces = {
      for (final code in (c['v2']! as Map<String, Object?>)['spaces']! as List<Object?>) int.parse('$code', radix: 16),
    };
    for (var code = 0; code < 0x10000; code++) {
      final text = String.fromCharCode(code);
      expect(isSpace(code), spaces.contains(code), reason: '$code');
      final hidden = redactText('Bearer${text}abcdef123456', Policy()).endsWith('[redacted]');
      expect(hidden, spaces.contains(code), reason: 'Bearer and $code');
    }
  });

  test('person.json: who is nobody, what decides a flag and what is kept', () async {
    final file = _load('person.json');
    if (file == null) return markTestSkipped('no contract/ folder');
    for (final k in _list(file, 'ids')) {
      expect(personId(k['id']), k['expected'], reason: 'the id: ${k['name']}');
    }
    Person person(Map<String, Object?> traits) => (
      id: 'u1',
      email: traits['email'] as String?,
      company: traits['company'] as String?,
      properties: readProperties(traits['properties'] as Map<String, Object?>?),
    );
    for (final k in _list(file, 'contexts')) {
      final traits = k['traits']! as Map<String, Object?>;
      // on the server only: a request without a user, and a device the app says
      if (k['id'] == null || traits.containsKey('device')) continue;
      final device = k['request_device'] as String? ?? 'app';
      final want = {'device': 'app', ...k['expected']! as Map<String, Object?>};
      expectJson(contextOf('u1', person(traits), device), want, 'the context: ${k['name']}');
    }
    for (final k in _list(file, 'kept')) {
      final traits = k['traits']! as Map<String, Object?>;
      final keep = (k['keep_properties']! as List<Object?>).cast<String>();
      expectJson(keptTraits(person(traits), keep), k['expected'], 'kept: ${k['name']}');
    }
  });

  test('sending.json: a burst of errors arrives before the app closes', () async {
    final file = _load('sending.json');
    if (file == null) return markTestSkipped('no contract/ folder');
    final given = file['case']! as Map<String, Object?>;
    final errors = given['errors']! as int;
    final answer = Duration(milliseconds: given['answer_ms']! as int);
    final atOnce = file['errors_at_once_device']! as int;
    final net = _Slow(answer);
    final c = Client(device: FakeDevice(null), transport: net);
    const options = FitaOptions(host: 'http://127.0.0.1:9');
    expect(await c.init('fita_br_pub_test1234567890', options), isTrue);
    for (var i = 0; i < errors; i++) {
      c.captureError(StateError('error $i'), null, null);
    }
    // a device has fewer requests at once than a server, and keeps what is left for the next launch: in the time the
    // case gives, one request at a time would send a quarter of this
    final within = Duration(milliseconds: given['within_ms']! as int);
    await c.flush(within);
    expect(net.most, atOnce);
    expect(net.arrived, greaterThanOrEqualTo(atOnce * (within.inMilliseconds ~/ answer.inMilliseconds - 1)));
    await c.close(Duration.zero);
  });

  test('ignore_errors.json', () {
    final file = _load('ignore_errors.json');
    if (file == null) return markTestSkipped('no contract/ folder');
    for (final k in _list(file, 'cases')) {
      final patterns = <Pattern>[
        for (final p in k['patterns']! as List<Object?>) p is Map ? RegExp(p['regex']! as String) : p! as String,
      ];
      final error = k['error']! as Map<String, Object?>;
      expect(
        isIgnored(patterns, error['type']! as String, error['message']! as String),
        k['ignored'],
        reason: '${k['name']}',
      );
    }
  });

  test('burst.json', () {
    final file = _load('burst.json');
    if (file == null) return markTestSkipped('no contract/ folder');
    final standard = file['default']! as Map<String, Object?>;
    expect(const FitaBurst().max, standard['max']);
    expect(const FitaBurst().period.inMilliseconds, standard['period_ms']);
    for (final k in _list(file, 'cases')) {
      final limits = k['limits']! as Map<String, Object?>;
      final burst = Burst(limits['max']! as int, limits['period_ms']! as int);
      final moments = (k['logs']! as List<Object?>).cast<int>();
      final levels = (k['levels'] as List<Object?>?)?.cast<String>();
      final flushAt = k['flush_at'] as int?;
      final kept = <int>[];
      final summaries = <Map<String, Object?>>[];
      var flushed = false;
      void flush() {
        flushed = true;
        final n = burst.drain();
        if (n > 0) summaries.add({'before': 'flush', 'dropped': n});
      }

      for (final (i, at) in moments.indexed) {
        if (flushAt != null && !flushed && at > flushAt) flush();
        final level = levels?[i] ?? 'info';
        final (:keep, :dropped) = burst.admit(at, high: level == 'warn' || level == 'error');
        if (dropped > 0) summaries.add({'before': i, 'dropped': dropped});
        if (keep) kept.add(i);
      }
      // the last case says only what was dropped by then
      if (flushAt != null && !flushed) flush();
      expectJson(kept, k['kept'], 'kept: ${k['name']}');
      expectJson(summaries, k['summaries'], 'said: ${k['name']}');
    }
  });

  test('log-lines.json: the names and each line', () async {
    final file = _load('log-lines.json');
    if (file == null) return markTestSkipped('no contract/ folder');
    expect(file['version'], 2);
    expect(file['max_bytes'], maxLineBytes);
    expectJson(
      {'message': messageNames, 'level': levelNames, 'time': timeNames, 'levels': levelOfName},
      file['names'],
      'the names',
    );
    for (final k in _list(file, 'cases')) {
      final line = k['line']! as String;
      final level = k['level']! as String;
      final want = k['expected']! as Map<String, Object?>;
      final got = readLogLine(line, level);
      expectJson(
        {
          'message': got?.message ?? line,
          'level': got?.level ?? level,
          'fields': got == null ? null : redact(got.fields, Policy()),
        },
        want,
        'the line: ${k['name']}',
      );
    }
    expect(readLogLine('{"a":"${'x' * maxLineBytes}"}', 'info'), isNull);
    expect(readLogLine('{"a":"${'é' * (maxLineBytes ~/ 2)}"}', 'info'), isNull, reason: 'the cap is in bytes');
  });

  test('error_details.json', () {
    final file = _load('error_details.json');
    if (file == null) return markTestSkipped('no contract/ folder');
    expect(errors.detailNames, file['names']);
    for (final k in _list(file, 'cases')) {
      Object? error;
      for (final link in _list(k, 'chain').reversed) {
        error = _Fields({...link, 'cause': ?error});
      }
      expectJson(errors.errorDetails(error), k['expected'], 'the details: ${k['name']}');
    }
    final long = errors.errorDetails(_Fields({'code': 'x' * 500}));
    expect(long['error.code'], hasLength(file['max_text']! as int));
    for (final k in _list(file, 'groups')) {
      final group = _Fields({
        'errors': [for (final m in k['errors']! as List<Object?>) _Chained(m! as String, null)],
      }, k['message']! as String);
      final got = [for (final v in errors.exceptionValues(group, null)) v['value']];
      expectJson(got, k['expected'], 'the group: ${k['name']}');
    }
    final nothing = errors.exceptionValues(null, null).single;
    expect(nothing['type'], 'Error');
    expect(nothing['value'], startsWith(file['nothing']! as String));
    final many = _Fields({
      'errors': [for (var i = 0; i < 30; i++) _Chained('$i', null)],
    }, 'many');
    expect(errors.exceptionValues(many, null), hasLength(file['max_errors']! as int));
  });

  test('text.json: the cut does not split a character', () {
    final file = _load('text.json');
    if (file == null) return markTestSkipped('no contract/ folder');
    for (final c in _list(file, 'cut').where((c) => c['units'] == 'utf16')) {
      expect(cut(c['text']! as String, c['max']! as int), c['expected'], reason: '${c['name']}');
    }
  });

  test('text.json: the half the app sent becomes U+FFFD in everything that goes out', () async {
    final file = _load('text.json');
    if (file == null) return markTestSkipped('no contract/ folder');
    for (final c in _list(file, 'broken').where((c) => c['utf16'] != null)) {
      final text = String.fromCharCodes([for (final u in c['utf16']! as List<Object?>) u! as int]);
      final want = c['expected']! as String;
      final net = FakeTransport();
      final client = Client(device: FakeDevice(null), transport: net);
      const options = FitaOptions(host: 'http://127.0.0.1:9');
      expect(await client.init('fita_br_pub_test1234567890', options), isTrue);
      client.identify('u_1', company: text);
      client.log('info', 'good', null);
      client.log('info', text, {text: text});
      client.track(text, {text: text});
      client.captureError(StateError(text), null, {text: text});
      expect(await client.flush(const Duration(seconds: 10)), isTrue);
      expect(await eventually(() => net.flagRequests.any((f) => (f['context']! as Map)['company'] == want)), isTrue);
      await client.close(const Duration(seconds: 10));
      final reason = '${c['name']}';
      for (final s in net.sent) {
        expect(_halves(s.url.endsWith('/envelope/') ? s.body.split('\n')[2] : s.body), isEmpty, reason: reason);
      }
      final logs = net.items('/v1/logs');
      expect([for (final l in logs) l['message']], ['good', want], reason: reason);
      expect(logs.last[want], want, reason: reason);
      expect([for (final e in net.items('/v1/events')) e['name']], contains(want), reason: reason);
      final raw = net.to('/api/1/envelope/').single.body.split('\n');
      final event = net.errors.single;
      expect(((event['exception']! as Map)['values'] as List).last, containsPair('value', want), reason: reason);
      expect(event['extra'], {want: want}, reason: reason);
      expect((jsonDecode(raw[1]) as Map)['length'], utf8.encode(raw[2]).length, reason: reason);
    }
  });

  test('keys.json', () {
    final c = _load('keys.json');
    if (c == null) return markTestSkipped('no contract/ folder');
    for (final k in _list(c, 'keys')) {
      final got = parseKey(k['input'] as String?);
      final want = k['expected']! as Map<String, Object?>;
      if (want['error'] == true) {
        expect(got.ok, isFalse, reason: 'rejects the key ${k['input']}');
      } else {
        expect(got.ok, isTrue, reason: 'accepts the key ${k['input']}');
        expectJson({'value': got.value, 'region': got.region, 'kind': got.kind}, want, 'the key ${k['input']}');
      }
      cases++;
    }
    for (final h in _list(c, 'hosts')) {
      expectJson(safeHost(h['input'] as String?), h['expected'], 'the host ${h['input']}');
    }
    for (final g in _list(c, 'regions')) {
      expectJson(regionHost(g['region']! as String), g['expected'], 'the region ${g['region']}');
    }
  });

  test('errors.json', () {
    final c = _load('errors.json');
    if (c == null) return markTestSkipped('no contract/ folder');
    for (final k in _list(c, 'chains')) {
      // the chain as the app sees it (the error first, then its cause), built with the cause field
      final links = _list(k, 'chain');
      Object? error;
      for (final link in links.reversed) {
        error = _Chained(link['value']! as String, error);
      }
      final got = errors.exceptionValues(error, null);
      final want = _list(k, 'expected');
      // the type, in Dart, is the class's; what the contract checks is the order, by the message
      expectJson([for (final v in got) v['value']], [for (final v in want) v['value']], 'the chain: ${k['name']}');
    }
    for (final k in _list(c, 'envelopes')) {
      final event = k['event']! as Map<String, Object?>;
      final lines = utf8.decode(errors.envelope(event, sdkInfo, '2026-01-01T00:00:00.000Z')).split('\n');
      final item = jsonDecode(lines[1]) as Map<String, Object?>;
      expectJson(item['length'], k['expected_length'], 'the length in the envelope');
      expectJson(utf8.encode(jsonEncode(event)).length, k['expected_length'], 'the bytes of the event');
      expectJson(lines[3], '', 'the end of the envelope');
    }
  });

  tearDownAll(() {
    if (File('../../contract/redact.json').existsSync()) {
      expect(cases, greaterThan(170), reason: 'cases: $cases');
    }
  });
}
