// The queue alone: the wait between attempts, the device's clock changing, the folder that cannot be read, the caps
// and what the device kept.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fita_sh/src/lane.dart';
import 'package:fita_sh/src/transport.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';

const _retry = SendResult(false, true, retryAfter: 0.02);

void main() {
  late Directory tmp;
  late int now;
  final sent = <String>[];
  final refused = <String>[];
  var dropped = 0;
  var answers = <SendResult>[];
  final lanes = <Lane>[];

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('fita-queue-');
    now = DateTime.now().millisecondsSinceEpoch;
    sent.clear();
    refused.clear();
    dropped = 0;
    answers = [];
  });
  tearDown(() async {
    for (final lane in lanes) {
      await lane.close();
    }
    lanes.clear();
    await deleteFolder(tmp);
  });

  Lane lane({
    Directory? dir,
    int maxItems = 1,
    int maxMemory = 1 << 20,
    int maxDisk = 1 << 20,
    Duration interval = Duration.zero,
    int parallel = 1,
    Future<SendResult> Function(String body)? answer,
  }) {
    final created = Lane(
      dir: dir,
      maxItems: maxItems,
      maxBytes: 1 << 20,
      maxMemory: maxMemory,
      maxDisk: maxDisk,
      interval: interval,
      parallel: parallel,
      joiner: (items) => utf8.encode(items.map(utf8.decode).join(',')),
      sender: (body) async {
        sent.add(utf8.decode(body));
        if (answer != null) return answer(sent.last);
        return answers.isEmpty ? SendResult.sent : answers.removeAt(0);
      },
      onRefused: (status, code) => refused.add('$status $code'),
      onDropped: (count) => dropped += count,
      now: () => now,
    );
    lanes.add(created);
    return created;
  }

  Directory folder() => Directory('${tmp.path}/logs')..createSync(recursive: true);

  File saved(int createdAt, String id, String body, {int priority = 1}) =>
      File('${folder().path}/$createdAt-$id-$priority-1.json')..writeAsStringSync(body);

  Future<bool> flush(Lane l) => l.flush(const Duration(seconds: 5));

  test('a batch that fails goes out again after Retry-After, in order, and only once', () async {
    answers = [_retry];
    final l = lane()..start();
    l
      ..push(utf8.encode('one'), 1)
      ..push(utf8.encode('two'), 1);
    expect(await eventually(() => sent.length == 3), isTrue);
    expect(sent, ['one', 'one', 'two']);
    expect(await flush(l), isTrue);
  });

  test('the wait without Retry-After starts at 1 s', () async {
    answers = [SendResult.again];
    final l = lane()..start();
    final watch = Stopwatch()..start();
    l.push(utf8.encode('one'), 1);
    expect(await eventually(() => sent.length == 2), isTrue);
    expect(watch.elapsedMilliseconds, inInclusiveRange(900, 3000));
  });

  // with testWidgets' fake time, which moves when the test tells it to
  testWidgets('the device\'s clock set back does not stretch the wait', (tester) async {
    answers = [SendResult.again];
    final l = lane()..start();
    l.push(utf8.encode('one'), 1);
    await tester.pump();
    expect(sent, ['one']);
    now -= const Duration(days: 400).inMilliseconds;
    l.push(utf8.encode('two'), 1);
    await tester.pump(const Duration(milliseconds: 900));
    expect(sent, ['one'], reason: 'the new item waits too');
    await tester.pump(const Duration(milliseconds: 100));
    expect(sent, ['one', 'one', 'two']);
  });

  test('flush returns on time, even with the device\'s clock stopped', () async {
    final l = lane();
    final watch = Stopwatch()..start();
    expect(await l.flush(const Duration(milliseconds: 200)), isFalse);
    expect(watch.elapsedMilliseconds, inInclusiveRange(150, 1000));
  });

  test('what this launch wrote before reading the folder does not go out twice', () async {
    saved(now - 1000, '0000abcd', 'from last time');
    final l = lane(dir: folder());
    l.push(utf8.encode('from now'), 3);
    await l.persistNow();
    expect(await eventually(() => l.size == 1), isTrue);
    l.start();
    expect(await flush(l), isTrue);
    expect(sent, ['from last time', 'from now']);
    expect(folder().listSync(), isEmpty);
  });

  test('a batch whose file is gone does not stop the others, and is not a rejection', () async {
    final gone = saved(now - 2000, '0000abcd', 'gone');
    saved(now - 1000, '0000abce', 'stays');
    answers = [_retry];
    final l = lane(dir: folder())..start();
    expect(await eventually(() => sent.length == 1), isTrue);
    gone.deleteSync();
    expect(await flush(l), isTrue);
    expect(sent, ['gone', 'stays']);
    expect(refused, isEmpty);
  });

  test('when it cannot be written, the batch stays in memory and goes out', () async {
    // where there should be a folder, there is a file
    final blocked = File('${tmp.path}/taken')..writeAsStringSync('x');
    final l = lane(dir: Directory(blocked.path))..start();
    l.push(utf8.encode('one'), 1);
    expect(await flush(l), isTrue);
    expect(sent, ['one']);
  });

  test('a rejection warns and throws it away', () async {
    answers = [const SendResult(false, false, status: 400, code: 'invalid')];
    final l = lane(dir: folder())..start();
    l.push(utf8.encode('one'), 1);
    expect(await flush(l), isTrue);
    expect(refused, ['400 invalid']);
    expect(folder().listSync(), isEmpty);
  });

  test('full memory throws away the oldest debug, and never the error', () async {
    final l = lane(maxItems: 100, maxMemory: 100, interval: const Duration(hours: 1))..start();
    l
      ..push(utf8.encode('e' * 40), 3)
      ..push(utf8.encode('d' * 20), 0)
      ..push(utf8.encode('D' * 20), 0)
      ..push(utf8.encode('i' * 25), 1);
    expect(dropped, 1);
    expect(await flush(l), isTrue);
    expect(sent.single.split(','), ['e' * 40, 'D' * 20, 'i' * 25]);
  });

  test('a full folder throws away the batch with the lowest priority, and not the one being sent', () async {
    for (final (i, priority) in [0, 3, 0, 1].indexed) {
      saved(now - 1000 + i, '0000000$i', '$i' * 40, priority: priority);
    }
    final l = lane(dir: folder(), maxDisk: 100)..start();
    expect(await flush(l), isTrue);
    expect(dropped, 2);
    expect(sent, ['1' * 40, '3' * 40]);
  });

  test('after close, nothing goes in, and what was in memory stays on the device', () async {
    final l = lane(dir: folder(), maxItems: 10, interval: const Duration(hours: 1));
    l.push(utf8.encode('one'), 1);
    await l.close();
    l.push(utf8.encode('two'), 1);
    expect(sent, isEmpty);
    expect([for (final f in folder().listSync().cast<File>()) f.readAsStringSync()], ['one']);
  });

  test('up to four requests at once, and a single one after a failure', () async {
    final open = <String, Completer<SendResult>>{};
    final queue = lane(parallel: 4, answer: (body) => (open[body] = Completer()).future);
    queue.start();
    for (var i = 0; i < 6; i++) {
      queue.push(utf8.encode('$i'), 1);
    }
    expect(await eventually(() => sent.length == 4), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(sent, ['0', '1', '2', '3']);
    // the four that failed together count as one failure, and what comes next goes alone
    final first = Map.of(open);
    open.clear();
    for (final request in first.values) {
      request.complete(_retry);
    }
    expect(await eventually(() => open.isNotEmpty), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(open.keys, ['0'], reason: 'one asks whether Fita is back');
    open.remove('0')!.complete(SendResult.sent);
    expect(await eventually(() => open.length == 4), isTrue, reason: 'and the others go when it answers');
    for (final request in open.values.toList()) {
      request.complete(SendResult.sent);
    }
    expect(await eventually(() => sent.length == 10), isTrue);
    open['5']!.complete(SendResult.sent);
    expect(await eventually(() => queue.size == 0), isTrue);
  });

  test('the full device does not delete what is being sent', () async {
    final open = <String, Completer<SendResult>>{};
    final queue = lane(dir: tmp, parallel: 2, maxDisk: 6, answer: (body) => (open[body] = Completer()).future);
    queue.start();
    queue
      ..push(utf8.encode('aaa'), 1)
      ..push(utf8.encode('bbb'), 1);
    expect(await eventually(() => sent.length == 2), isTrue);
    queue
      ..push(utf8.encode('ccc'), 1)
      ..push(utf8.encode('ddd'), 1);
    expect(await eventually(() => dropped == 2), isTrue);
    for (final request in open.values.toList()) {
      request.complete(SendResult.sent);
    }
    expect(await eventually(() => queue.size == 0), isTrue);
    expect(sent, unorderedEquals(['aaa', 'bbb']));
  });
}
