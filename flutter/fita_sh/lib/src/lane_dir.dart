// A queue's folder on the device: one file per batch, already in the request's format. The name keeps what the
// queue needs to know without opening the file: when it was created, a random piece, the highest priority and how
// many items it has. It is the same format as in the Android SDK.

import 'dart:io';
import 'dart:math';

import 'ids.dart';

/// What is older than this is thrown away.
const maxAge = Duration(hours: 24);

final _fileName = RegExp(r'^([0-9]{1,15})-([0-9a-f]{8})-([0-3])-([0-9]{1,4})\.json$');

/// A batch ready to go: in a file or, with nowhere to write, in memory.
class Batch {
  Batch._(
    this._file,
    this._body, {
    required this.createdAt,
    required this.priority,
    required this.count,
    required this.size,
  });

  final File? _file;
  final List<int>? _body;

  /// When it was created, in ms.
  final int createdAt;

  /// The highest priority among the items.
  final int priority;

  /// How many items it has.
  final int count;

  /// The size, in bytes.
  final int size;

  /// The request's body, or `null` if the file is gone.
  Future<List<int>?> read() async {
    if (_file == null) return _body;
    try {
      return await _file.readAsBytes();
    } catch (_) {
      return null;
    }
  }

  /// Deletes the file. If that fails, the batch comes back on the next launch and is sent again: better than losing it.
  Future<void> delete() => _quietly(() async => _file?.delete());
}

Future<void> _quietly(Future<void> Function() step) async {
  try {
    await step();
  } catch (_) {
    // carries on
  }
}

/// Writes and reads the batches of a queue.
class LaneDir {
  /// In the folder [_dir], or only in memory without it.
  LaneDir(this._dir);

  final Directory? _dir;

  /// The batch with the [body], written. Without a folder, or if it cannot be written, it stays in memory.
  Future<Batch> write(List<int> body, {required int createdAt, required int priority, required int count}) async {
    final name = '$createdAt-${hex(4)}-$priority-${min(count, 9999)}.json';
    final file = await _save(name, body);
    return Batch._(
      file,
      file == null ? body : null,
      createdAt: createdAt,
      priority: priority,
      count: count,
      size: body.length,
    );
  }

  // through the temporary file: the batch is never left half written
  Future<File?> _save(String name, List<int> body) async {
    final dir = _dir;
    if (dir == null) return null;
    final tmp = File('${dir.path}/$name.tmp');
    try {
      await dir.create(recursive: true);
      await tmp.writeAsBytes(body, flush: true);
      return await tmp.rename('${dir.path}/$name');
    } catch (_) {
      await _quietly(tmp.delete);
      return null;
    }
  }

  /// The batches left on the device last time, from the oldest to the newest. The old ones, the half written file
  /// (`.tmp`) and whatever does not belong to the queue are deleted.
  Future<List<Batch>> load(int now) async {
    final found = <Batch>[];
    final dir = _dir;
    try {
      if (dir == null || !dir.existsSync()) return found;
      await for (final entity in dir.list(followLinks: false)) {
        final batch = _batch(entity, now);
        if (batch != null) {
          found.add(batch);
        } else {
          await _quietly(() => entity.delete(recursive: true));
        }
      }
    } catch (_) {
      // the folder cannot be read: carries on with what has already come
    }
    return found..sort((a, b) => a.createdAt.compareTo(b.createdAt));
  }

  /// Deletes the folder, with everything in it.
  Future<void> clear() => _quietly(() async => _dir?.delete(recursive: true));

  static Batch? _batch(FileSystemEntity entity, int now) {
    final m = _fileName.firstMatch(entity.path.substring(entity.path.lastIndexOf('/') + 1));
    if (m == null || entity is! File) return null;
    final createdAt = int.parse(m[1]!);
    if ((now - createdAt).abs() > maxAge.inMilliseconds) return null;
    try {
      return Batch._(
        entity,
        null,
        createdAt: createdAt,
        priority: int.parse(m[3]!),
        count: int.parse(m[4]!),
        size: entity.lengthSync(),
      );
    } on FileSystemException {
      // gone in the middle of the read: the other batches have nothing to do with it
      return null;
    }
  }
}
