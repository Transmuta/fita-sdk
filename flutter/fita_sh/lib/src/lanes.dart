// The queues, one per destination: the errors, the logs and the events. The device's cap is split among them, so that
// a full one does not take another's place. The device's traces have a small one of their own, on top of that cap, which
// only opens when Fita says there is something to send. The session recording has only what the others leave of the cap.

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'config.dart';
import 'guard.dart';
import 'lane.dart';
import 'traces.dart' show otlpEnvelope;
import 'transport.dart';

const _mega = 1024 * 1024;

// what a device sends together (contract/sending.json)
const _errorsAtOnce = 4;

// the traces' cap, in memory and on the device, and how long they gather: they are in no hurry
const _spansCap = _mega ~/ 2;
const _spansInterval = Duration(seconds: 5);

// what the recording may take in memory, and the pause between two of its chunks: at most 20 of the ones kept offline go
// in a minute (contract/device_replay.json)
const _replaysCap = _mega;
const _replaysGap = Duration(seconds: 3);

/// A client's queues.
class Lanes {
  /// Inside the folder [root] (without it, in memory), with the client's clock.
  Lanes(this._config, Directory? root, this._transport, this._guard, int Function() now) {
    // the cap in fifths, divided before multiplying: a huge cap does not overflow
    final fifth = _config.bufferBytes ~/ 5;
    final batch = _config.batch;
    Lane list(String name, String label, {required int maxMemory, required int maxDisk}) => Lane(
      dir: _folder(root, name),
      maxItems: batch.maxItems,
      maxBytes: batch.maxBytes,
      maxMemory: maxMemory,
      maxDisk: maxDisk,
      interval: batch.interval,
      joiner: _array,
      sender: _post('/v1/$name', _config.headers),
      onRefused: _refused(label),
      onDropped: _dropped(label),
      now: now,
    );
    logs = list('logs', 'logs', maxMemory: _mega, maxDisk: 3 * fifth);
    events = list('events', 'events', maxMemory: _mega ~/ 2, maxDisk: fifth);
    // one error per envelope, and right away: the app may crash soon after
    errors = Lane(
      dir: _folder(root, 'errors'),
      maxItems: 1,
      maxBytes: _mega,
      maxMemory: _mega,
      maxDisk: fifth,
      interval: Duration.zero,
      parallel: _errorsAtOnce,
      joiner: (items) => items.single,
      sender: _post('/api/1/envelope/', _config.envelopeHeaders),
      onRefused: _refused('errors'),
      onDropped: _dropped('errors'),
      now: now,
    );
    spans = Lane(
      dir: _folder(root, 'traces'),
      maxItems: batch.maxItems,
      maxBytes: batch.maxBytes,
      maxMemory: _spansCap,
      maxDisk: _spansCap,
      interval: Duration(microseconds: max(batch.interval.inMicroseconds, _spansInterval.inMicroseconds)),
      joiner: _otlp(_config),
      sender: _post('/v1/traces', _config.headers),
      onRefused: _refusedSpans,
      onDropped: _dropped('traces'),
      now: now,
    );
    final post = _post('/v1/replay', _config.headers);
    replays = Lane(
      dir: _folder(root, 'replay'),
      maxItems: 1,
      maxBytes: _mega,
      maxMemory: _replaysCap,
      maxDisk: _config.bufferBytes,
      interval: Duration.zero,
      gap: _replaysGap,
      after: [errors, logs, events],
      joiner: (items) => items.single,
      sender: (body) async => _wifiOnly && !await isOnWifi() ? SendResult.again : await post(body),
      onRefused: _refusedReplay,
      onDropped: (_) {}, // on a device long without internet, that is what is expected
      now: now,
    );
  }

  final Config _config;
  final Transport _transport;
  final Guard _guard;

  /// The errors.
  late final Lane errors;

  /// The logs.
  late final Lane logs;

  /// The Analytics events.
  late final Lane events;

  /// The device's traces.
  late final Lane spans;
  bool _spansOpen = false;

  /// Fita does not take this project's device traces.
  void Function() onSpansOff = () {};

  /// The session recording.
  late final Lane replays;
  bool _replaysOpen = false;
  bool _wifiOnly = false;

  /// Fita does not take this project's recording.
  void Function() onReplaysOff = () {};

  /// Whether the device is on Wi-Fi.
  Future<bool> Function() isOnWifi = () async => false;

  // the errors first, in everything
  Iterable<Lane> get _all => [errors, logs, events, if (_spansOpen) spans];

  // what the app waits for when it flushes is the rest: the recording may be waiting for Wi-Fi
  Iterable<Lane> get _withReplays => [..._all, if (_replaysOpen) replays];

  /// How many items are waiting.
  int get size => _all.fold(0, (n, lane) => n + lane.size);

  /// They start, sending what was left on the device last time.
  void start() => _all.forEach((lane) => lane.start());

  /// The device's traces are on: the ones left on the device last time go too.
  void openSpans() {
    _spansOpen = true;
    spans.start();
  }

  /// Throws away the device's traces that were not sent, the ones left from last time included.
  void dropSpans() => spans.clear();

  /// Fita takes the recording: the chunks left on the device last time go too.
  void openReplays({required bool wifiOnly}) {
    _wifiOnly = wifiOnly;
    _replaysOpen = true;
    replays.start();
  }

  /// Puts a [chunk] of the recording in the queue.
  void sendReplay(List<int> chunk) {
    if (_replaysOpen) replays.push(chunk, 1);
  }

  /// Throws away what was recorded and not sent, also from the device.
  void dropReplays() {
    _replaysOpen = false;
    replays.clear();
  }

  /// They send what they have right away.
  void wake() => _withReplays.forEach((lane) => lane.wake());

  /// They write to the device, right away, what is in memory.
  Future<void> persist() => Future.wait([for (final lane in _withReplays) lane.persistNow()]);

  /// They send what they have and wait for up to [timeout]. `true` if all of them emptied.
  Future<bool> flush(Duration timeout) async {
    if (_replaysOpen) replays.wake();
    final empty = await Future.wait([for (final lane in _all) lane.flush(timeout)]);
    return !empty.contains(false);
  }

  /// They accept nothing more. What was not sent stays on the device.
  Future<void> close() => Future.wait([for (final lane in _withReplays) lane.close()]);

  static Directory? _folder(Directory? root, String name) => root == null ? null : Directory('${root.path}/$name');

  Sender _post(String path, Map<String, String> headers) =>
      (body) => _transport.send('${_config.host}$path', headers, body);

  // the items, each one already in JSON, in a JSON list
  static List<int> _array(List<List<int>> items) => _joined(const [0x5b], items, const [0x5d]);

  // the spans, in OTLP
  static Joiner _otlp(Config config) {
    final around = otlpEnvelope({
      'fita.device': 'app',
      'service.name': config.service,
      'service.version': config.release,
      'deployment.environment.name': config.env,
      'os.name': config.device.os,
    });
    return (items) => _joined(around.before, items, around.after);
  }

  static List<int> _joined(List<int> before, List<List<int>> items, List<int> after) {
    final out = BytesBuilder(copy: false)..add(before);
    for (final (i, item) in items.indexed) {
      if (i > 0) out.addByte(0x2c);
      out.add(item);
    }
    return (out..add(after)).takeBytes();
  }

  void _refusedSpans(int status, String code) {
    // turned off in Fita after the last answer: nothing for the app's team to do
    if (code != 'public_key') _refused('traces')(status, code);
    if (status == 403) onSpansOff();
  }

  // a chunk that Fita did not understand, or of a screen that it does not record, is only thrown away
  void _refusedReplay(int status, String code) {
    if (status == 400 || status == 413 || code == 'replay_page_off') return;
    if (code != 'replay_off') {
      _guard.warn(
        'refused:replay:$status',
        'the session recording was rejected ($status $code), and stops until the app opens again.',
      );
    }
    onReplaysOff();
  }

  void Function(int status, String code) _refused(String label) => (status, code) {
    final hint = switch (status) {
      401 => 'the key was rejected; check the project\'s public key',
      403 =>
        'rejected ($code): the plan does not include the product, the workspace is suspended, or the project does '
            'not accept logs from the app (in the project settings)',
      _ when code == 'redirect' =>
        'the address answered with a redirect ($status), which the SDK does not follow; check the host',
      _ => 'rejected ($status $code)',
    };
    _guard.warn('refused:$label:$status', '$label: $hint. What was rejected is not sent again.');
  };

  void Function(int count) _dropped(String label) =>
      (count) => _guard.warn(
        'dropped:$label',
        'the $label queue is full (no internet for a long time?): $count items dropped, lowest level first.',
      );
}
