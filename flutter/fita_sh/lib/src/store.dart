// What the SDK keeps on the device besides the queue: the device's id, the visit and the last flags. One small file
// per topic, in the SDK's folder, outside the backup (a backup restored on another device does not bring this one's
// id along). Nothing here throws: without a folder, everything stays in memory.

import 'dart:convert';
import 'dart:io';

import 'safe.dart';

// nothing the SDK keeps comes close to this: a bigger file is not its own
const _max = 64 * 1024;

/// The SDK's small files.
class Store {
  /// In the folder [dir], or only in memory without it.
  Store(this.dir);

  /// The folder.
  final Directory? dir;

  // the writes and the deletions, one at a time (two on the same temporary file would run over each other)
  Future<void> _last = Future.value();

  Future<void> _serial(Future<void> Function() op) {
    final next = _last.then((_) => op(), onError: (Object _) => op());
    _last = next.then((_) {}, onError: (Object _) {});
    return _last;
  }

  /// Finishes when the writes and the deletions asked for so far have reached the disk.
  Future<void> get settled => _last;

  /// The text stored in [name], or `null`.
  Future<String?> read(String name) async {
    final d = dir;
    if (d == null) return null;
    try {
      final f = File('${d.path}/$name');
      if (await f.length() > _max) return null;
      return utf8.decode(await f.readAsBytes(), allowMalformed: true);
    } catch (_) {
      return null;
    }
  }

  /// The JSON stored in [name], or `null` if there is none that can be read.
  Future<Object?> readJson(String name) async {
    final text = await read(name);
    return text == null ? null : attempt<Object?>(() => jsonDecode(text), null);
  }

  /// Stores [text] in [name], all at once (the file is never left half written).
  Future<void> write(String name, String text) => _serial(() => _write(name, text));

  Future<void> _write(String name, String text) async {
    final d = dir;
    if (d == null) return;
    final tmp = File('${d.path}/$name.tmp');
    try {
      await d.create(recursive: true);
      await tmp.writeAsString(text, flush: true);
      await tmp.rename('${d.path}/$name');
    } catch (_) {
      try {
        await tmp.delete();
      } catch (_) {
        // carries on
      }
    }
  }

  /// Deletes [name].
  Future<void> delete(String name) => _serial(() => _delete(name));

  Future<void> _delete(String name) async {
    final d = dir;
    if (d == null) return;
    try {
      await File('${d.path}/$name').delete();
    } catch (_) {
      // carries on
    }
  }
}
