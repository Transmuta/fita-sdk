// An item's path to the queue, the same for all of them: the app's `beforeSend`, redaction, always after it, and
// the JSON. In `development`, it stops at the console.

import 'dart:convert';

import 'config.dart';
import 'guard.dart';
import 'lane.dart';
import 'options.dart';
import 'redact.dart';
import 'safe.dart';
import 'text.dart';

/// The door to the queues.
class Outbox {
  /// With the configuration's `beforeSend` and redaction.
  Outbox(this._config, this._guard);

  final Config _config;
  final Guard _guard;

  /// Puts [data] in the queue [lane]. The [type] (`log`, `error`, `event` or `span`) is what `beforeSend` sees, and the
  /// [priority] is the one of `Lane.push`.
  void send(
    Lane lane,
    String type,
    Map<String, Object?> data,
    int priority, [
    List<int> Function(Map<String, Object?> clean) encode = encodeJson,
  ]) {
    final changed = _beforeSend(type, data);
    if (changed == null) return;
    final clean = redactItem(type, changed, _config.policy);
    if (_config.dryRun) {
      _guard.print('(development, not sent) $type ${jsonEncode(clean)}');
      return;
    }
    lane.push(encode(clean), priority);
  }

  Map<String, Object?>? _beforeSend(String type, Map<String, Object?> data) {
    final before = _config.options.beforeSend;
    if (before == null) return data;
    try {
      return before(FitaItem(type, data))?.data;
    } catch (e) {
      _guard.warn('before_send', 'beforeSend threw, and the item was sent without it: ${typeName(e)}');
      return data;
    }
  }
}
