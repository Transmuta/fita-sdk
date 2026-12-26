// The three queues, one per destination: the errors, the logs and the events. The device's cap is split among
// them, so that a full one does not take another's place.

import 'dart:io';
import 'dart:typed_data';

import 'config.dart';
import 'guard.dart';
import 'lane.dart';
import 'transport.dart';

const _mega = 1024 * 1024;

// what a device sends together (contract/sending.json)
const _errorsAtOnce = 4;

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

  // the errors first, in everything
  late final List<Lane> _all = [errors, logs, events];

  /// How many items are waiting.
  int get size => _all.fold(0, (n, lane) => n + lane.size);

  /// They start, sending what was left on the device last time.
  void start() => _each((lane) => lane.start());

  /// They send what they have right away.
  void wake() => _each((lane) => lane.wake());

  /// They write to the device, right away, what is in memory.
  Future<void> persist() => Future.wait([for (final lane in _all) lane.persistNow()]);

  /// They send what they have and wait for up to [timeout]. `true` if all three emptied.
  Future<bool> flush(Duration timeout) async {
    final empty = await Future.wait([for (final lane in _all) lane.flush(timeout)]);
    return !empty.contains(false);
  }

  /// They accept nothing more. What was not sent stays on the device.
  Future<void> close() => Future.wait([for (final lane in _all) lane.close()]);

  void _each(void Function(Lane lane) step) => _all.forEach(step);

  static Directory? _folder(Directory? root, String name) => root == null ? null : Directory('${root.path}/$name');

  Sender _post(String path, Map<String, String> headers) =>
      (body) => _transport.send('${_config.host}$path', headers, body);

  // the items, each one already in JSON, in a JSON list
  static List<int> _array(List<List<int>> items) {
    final out = BytesBuilder(copy: false)..addByte(0x5b);
    for (final (i, item) in items.indexed) {
      if (i > 0) out.addByte(0x2c);
      out.add(item);
    }
    return (out..addByte(0x5d)).takeBytes();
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
