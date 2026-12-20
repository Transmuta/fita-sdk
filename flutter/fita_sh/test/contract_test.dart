// The contract shared by every SDK, read from the files in contract/ at the root of the repository, not from a
// copy. flags.json is left out: it is the flag decision on the server, with the rules in memory; in the app, Fita
// is the one that decides, and the SDK only reads the answer (POST /v1/flags).
//
// Outside the repository (in the package downloaded from pub.dev), the folder does not exist and the test is
// skipped; with FITA_CONTRACT=required (the CI), its absence is an error.

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:fita_sh/src/client.dart' show Client, sdkInfo;
import 'package:fita_sh/src/errors.dart' as errors;
import 'package:fita_sh/src/keys.dart';
import 'package:fita_sh/src/options.dart';
import 'package:fita_sh/src/redact.dart';
import 'package:fita_sh/src/text.dart';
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
    for (final k in _list(c, 'text')) {
      final policy = Policy(patterns: k['patterns'] == true);
      expectJson(redactText(k['input']! as String, policy), k['expected'], 'text: ${k['name']}');
    }
    final objects = _list(c, 'objects');
    expect(objects.length, greaterThanOrEqualTo(46));
    for (final k in objects) {
      final policy = _policy(k['options'] as Map<String, Object?>? ?? const {});
      final clean = redactText(k['input']! as String, policy);
      expectJson(clean, k['expected'], 'object: ${k['name']}');
      expectJson(redactText(clean, policy), clean, 'object, again on the redacted text: ${k['name']}');
    }
    for (final k in _list(c, 'fields')) {
      final policy = _policy(k['options']! as Map<String, Object?>);
      expectJson(redact(k['input'], policy), k['expected'], 'fields: ${k['name']}');
      expectJson(policy.refused, k['refused'], 'refused: ${k['name']}');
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
    String join(Object? pieces) =>
        [for (final p in (pieces! as List<Object?>).cast<List<Object?>>()) (p[0]! as String) * (p[1]! as int)].join();
    final slow = <String>[];
    final texts = [..._list(c, 'cost'), ..._list(c, 'objects_cost')];
    expect(texts.length, greaterThanOrEqualTo(20));
    for (final k in texts) {
      final input = join(k['input']);
      final best = [
        for (var i = 0; i < 3; i++)
          () {
            final watch = Stopwatch()..start();
            expect(redactText(input, Policy()) == join(k['expected']), isTrue, reason: 'text: ${k['name']}');
            return watch.elapsedMilliseconds;
          }(),
      ].reduce(min);
      if (best >= (c['cost_max_ms']! as int)) slow.add('${k['name']}: $best ms');
    }
    expect(slow, isEmpty);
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
      final got = errors.exceptionValues(error!, null);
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
      expect(cases, greaterThan(90), reason: 'cases: $cases');
    }
  });
}
