// A send queue, kept on the device: logs, errors or events, each one with its own folder.
//
// The item arrives in memory and, every 1 s (or 100 items, or 60 KB, whichever comes first), the batch becomes a
// file in the queue's folder, already in the request's format. Only then does the batch go over the network; the
// file is deleted when Fita confirms it, or when Fita rejects it (a 4xx is not repeated). Without internet, the
// files wait, and the send tries again in 1 s, 2 s, 4 s… up to 5 min, respecting `Retry-After`; with the app
// closed, they go out on the next launch. What is older than 24 h is thrown away. A queue can have several requests at
// once (the errors: Fita answers one only after storing it, and one at a time a burst would still be there when the
// app closes); after a failure a single one goes, to find out whether Fita is back.
//
// The folder has a cap: when full, the batch with the lowest priority goes first (`debug`, then `info`), from the
// oldest to the newest; errors have their own folder and are the last to go. Memory has a cap too, with the same
// order. It is the same rule as in the Android SDK. The files belong to `lane_dir.dart`.

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'lane_dir.dart';
import 'transport.dart';

/// An item in memory, already in JSON.
typedef _Item = ({List<int> data, int priority});

/// Sends a finished body. Never throws.
typedef Sender = Future<SendResult> Function(List<int> body);

/// Joins the items of a batch into the request's body.
typedef Joiner = List<int> Function(List<List<int>> items);

/// A queue. [onRefused] and [onDropped] are notifications, and must not throw.
class Lane {
  /// A queue with the folder [dir] (without a folder, it stays in memory).
  Lane({
    required Directory? dir,
    required this.maxItems,
    required this.maxBytes,
    required this.maxMemory,
    required this.maxDisk,
    required this.interval,
    required this.joiner,
    required this.sender,
    required this.onRefused,
    required this.onDropped,
    required int Function() now,
    this.parallel = 1,
    this.gap = Duration.zero,
    this.after = const [],
  }) : _dir = LaneDir(dir),
       _now = now;

  /// Items in a batch.
  final int maxItems;

  /// Bytes in a batch.
  final int maxBytes;

  /// The cap on memory.
  final int maxMemory;

  /// The cap on the folder.
  final int maxDisk;

  /// How long an item waits in memory before becoming a batch.
  final Duration interval;

  /// How many requests at once.
  final int parallel;

  /// The pause between two requests, while there is more to send: what was kept offline does not leave all at once.
  final Duration gap;

  /// The queues that share [maxDisk] with this one, and come first.
  final List<Lane> after;

  /// Joins the batch.
  final Joiner joiner;

  /// Sends the batch.
  final Sender sender;

  /// Fita rejected it (4xx or redirect).
  final void Function(int status, String code) onRefused;

  /// The queue filled up and threw items away.
  final void Function(int count) onDropped;

  final LaneDir _dir;
  final int Function() _now;

  List<_Item> _items = [];
  int _memoryBytes = 0;
  final List<Batch> _batches = [];
  int _diskBytes = 0;
  bool _started = false;
  bool _loaded = false;
  final Set<Batch> _flying = {}; // the ones being sent now
  int _failures = 0; // requests that went together and failed together are one
  int _persisting = 0;
  bool _closed = false;
  int _cleared = 0; // how many times: what was on its way to the device before the last one is thrown away
  Future<void>? _clearing;
  double _backoff = 0; // the wait of the last failure, in seconds
  Timer? _dueTimer; // what is in memory becomes a batch
  Timer? _retryTimer; // the wait after a failure: while there is one, nothing goes out
  final List<Completer<void>> _waiters = [];

  /// How many items are waiting, in memory and in the batches.
  int get size => _items.length + _batches.fold(0, (n, b) => n + b.count);

  bool get _busy => _items.isNotEmpty || _persisting > 0 || _batches.isNotEmpty || _flying.isNotEmpty || !_loaded;

  void _changed() {
    for (final waiter in _waiters) {
      waiter.complete();
    }
    _waiters.clear();
  }

  Future<void> _nextChange() {
    final waiter = Completer<void>();
    _waiters.add(waiter);
    return waiter.future;
  }

  /// Starts, sending what was left on the device last time.
  void start() {
    if (_started) return;
    _started = true;
    unawaited(_load());
  }

  /// One more item, already in JSON. [priority]: 0 debug, 1 info, 2 warning, 3 error.
  void push(List<int> data, int priority) {
    if (_closed) return;
    _items.add((data: data, priority: priority));
    _memoryBytes += data.length;
    var dropped = 0;
    if (_memoryBytes > maxMemory) dropped = _shedMemory();
    if (_items.length >= maxItems || _memoryBytes >= maxBytes || interval == Duration.zero) {
      unawaited(persistNow());
    } else {
      _dueTimer ??= Timer(interval, persistNow);
    }
    _report(dropped);
  }

  /// Asks for the send right away: what is in memory becomes a batch, and the retry wait ends.
  void wake() {
    _retryTimer?.cancel();
    _retryTimer = null;
    unawaited(persistNow());
    _pump();
  }

  /// Sends what it has and waits for up to [timeout]. `true` if the queue emptied.
  Future<bool> flush(Duration timeout) async {
    // the time that went by, not the time of day: the device's clock can change in the middle of the wait
    final watch = Stopwatch()..start();
    wake();
    while (_busy) {
      final left = timeout - watch.elapsed;
      if (left <= Duration.zero) return false;
      await _nextChange().timeout(left, onTimeout: () {});
    }
    return true;
  }

  /// What is in memory becomes a batch right away, and goes to the device.
  Future<void> persistNow() async {
    _dueTimer?.cancel();
    _dueTimer = null;
    final pending = <Future<void>>[];
    while (_items.isNotEmpty) {
      pending.add(_persist(_take()));
    }
    await Future.wait(pending);
  }

  /// Throws everything away, what is on the device included, also from before [start].
  void clear() {
    _cleared++;
    _items = [];
    _memoryBytes = 0;
    _batches.clear();
    _diskBytes = 0;
    _backoff = 0;
    _dueTimer?.cancel();
    _dueTimer = null;
    _retryTimer?.cancel();
    _retryTimer = null;
    _clearing = _dir.clear();
    _changed();
  }

  /// Accepts nothing more. What is in memory goes to the device, and the timers stop.
  Future<void> close() async {
    _closed = true;
    await persistNow();
    _retryTimer?.cancel();
    _changed();
  }

  void _report(int dropped) {
    if (dropped > 0) onDropped(dropped);
  }

  // Memory full: the lowest priority goes, from the oldest to the newest, down to 90% of the cap.
  int _shedMemory() {
    final target = maxMemory * 0.9;
    var dropped = 0;
    for (var priority = 0; priority < 4 && _memoryBytes > target; priority++) {
      final keep = <_Item>[];
      for (final item in _items) {
        if (_memoryBytes > target && item.priority == priority) {
          _memoryBytes -= item.data.length;
          dropped++;
        } else {
          keep.add(item);
        }
      }
      _items = keep;
    }
    return dropped;
  }

  // The folder full: the batch with the lowest priority goes, from the oldest to the newest, except the ones being
  // sent now.
  int _shedDisk() {
    var dropped = 0;
    final room = after.fold(maxDisk, (left, lane) => left - lane._diskBytes);
    while (_diskBytes > room && _batches.length > 1) {
      Batch? victim;
      for (final b in _batches) {
        if (!_flying.contains(b) && (victim == null || b.priority < victim.priority)) victim = b;
      }
      if (victim == null) break;
      unawaited(_remove(victim));
      dropped += victim.count;
    }
    return dropped;
  }

  Future<void> _remove(Batch batch) async {
    if (_batches.remove(batch)) _diskBytes -= batch.size;
    await batch.delete();
  }

  List<_Item> _take() {
    final batch = <_Item>[];
    var size = 0;
    for (final item in _items) {
      if (batch.length >= maxItems) break;
      if (batch.isNotEmpty && size + item.data.length > maxBytes) break;
      batch.add(item);
      size += item.data.length;
    }
    _items = _items.sublist(batch.length);
    _memoryBytes -= size;
    return batch;
  }

  /// The batch becomes a file (or stays in memory, without a folder) and enters the send queue.
  Future<void> _persist(List<_Item> items) async {
    _persisting++;
    final round = _cleared;
    if (_clearing != null) await _clearing;
    final batch = await _dir.write(
      joiner([for (final item in items) item.data]),
      createdAt: _now(),
      priority: items.fold(0, (highest, item) => max(highest, item.priority)),
      count: items.length,
    );
    _persisting--;
    if (round != _cleared) {
      await batch.delete();
      return _changed();
    }
    _batches.add(batch);
    _diskBytes += batch.size;
    _report(_shedDisk());
    _changed();
    _pump();
  }

  Future<void> _load() async {
    if (_clearing != null) await _clearing;
    final round = _cleared;
    final all = await _dir.load(_now());
    final found = round == _cleared ? all : const <Batch>[];
    // the ones from last time are older than the ones this run has already written
    _batches.insertAll(0, found);
    _diskBytes += found.fold(0, (n, b) => n + b.size);
    _report(_shedDisk());
    _loaded = true;
    _changed();
    _pump();
  }

  // Sends the first batches that are not being sent yet, up to the cap, if there is no wait.
  void _pump() {
    while (!_closed && _loaded && _retryTimer == null && _flying.length < (_backoff > 0 ? 1 : parallel)) {
      final next = _batches.where((b) => !_flying.contains(b)).firstOrNull;
      if (next == null) return;
      _flying.add(next);
      unawaited(_deliver(next));
    }
  }

  // Sends a batch and brings the queue up to date.
  Future<void> _deliver(Batch batch) async {
    final before = _failures;
    final expired = _now() - batch.createdAt > maxAge.inMilliseconds;
    final body = expired ? null : await batch.read();
    // without a body, the batch is too old or the file is gone: there is nothing to send
    final result = body == null ? null : await sender(body);
    if (result != null && result.retry) {
      if (_failures == before) {
        _failures++;
        _backoff = min(maxBackoff, _backoff > 0 ? _backoff * 2 : 1.0);
      }
      if (!_closed) _wait(result.retryAfter >= 0 ? result.retryAfter : _backoff);
    } else {
      // one that worked does not undo the wait another one was told to make in the meantime
      if (result != null && result.ok && _failures == before) _backoff = 0;
      if (result != null && !result.ok) onRefused(result.status, result.code);
      await _remove(batch);
    }
    _flying.remove(batch);
    _changed();
    if (gap > Duration.zero && _retryTimer == null && !_closed && _batches.isNotEmpty) _wait(gap.inMilliseconds / 1000);
    _pump();
  }

  void _wait(double seconds) {
    _retryTimer?.cancel();
    _retryTimer = Timer(Duration(milliseconds: (seconds * 1000).round()), () {
      _retryTimer = null;
      _pump();
    });
  }
}
