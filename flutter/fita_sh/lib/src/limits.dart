// The options with a range: a value outside it becomes the nearest limit, or the default, with a warning that says
// which one.

import 'options.dart';

/// The most Fita takes in a request with the public key is 100 items and 64 KB: what goes over would be lost.
const maxBatchItems = 100;

/// The same in bytes, with room to spare for what surrounds the items.
const maxBatchBytes = 60 * 1024;

const _minBatchBytes = 1024;
const _minInterval = Duration(milliseconds: 100);
const _maxInterval = Duration(seconds: 60);
const _defaultBuffer = 5 * 1024 * 1024;

/// How to warn: the topic and the message.
typedef Warn = void Function(String topic, String message);

/// The batch, within the limits.
FitaBatch readBatch(FitaBatch o, Warn warn) {
  final interval = o.interval < _minInterval
      ? _minInterval
      : o.interval > _maxInterval
      ? _maxInterval
      : o.interval;
  if (interval != o.interval) {
    warn('init:batch.interval', 'batch.interval goes from 0.1 s to 60 s: using ${interval.inMilliseconds / 1000} s.');
  }
  int within(String name, int value, int min, int max) {
    final kept = value.clamp(min, max);
    if (kept != value) warn('init:batch.$name', 'batch.$name goes from $min to $max: using $kept.');
    return kept;
  }

  return FitaBatch(
    interval: interval,
    maxItems: within('maxItems', o.maxItems, 1, maxBatchItems),
    maxBytes: within('maxBytes', o.maxBytes, _minBatchBytes, maxBatchBytes),
  );
}

/// The burst cap, or the default in place of one that means nothing.
FitaBurst readBurst(FitaBurst o, Warn warn) {
  if (o.max >= 0 && o.period >= const Duration(milliseconds: 1)) return o;
  const standard = FitaBurst();
  warn(
    'init:burst',
    'burst takes a max of 0 or more and a period of 1 ms or more: using ${standard.max} logs per '
        '${standard.period.inSeconds} s.',
  );
  return standard;
}

/// The cap on what waits on the device, in bytes.
int readBuffer(int bytes, Warn warn) {
  if (bytes > 0) return bytes;
  warn('init:bufferBytes', 'bufferBytes must be more than 0: using ${_defaultBuffer ~/ (1024 * 1024)} MB.');
  return _defaultBuffer;
}

/// The log [levels] there are, in order, and the one [asked] for; without it, `info` in production and `debug`
/// elsewhere.
String readLevel(String? asked, String env, Iterable<String> levels, Warn warn) {
  final standard = env == 'production' ? 'info' : 'debug';
  final level = asked?.toLowerCase();
  if (level == null || levels.contains(level)) return level ?? standard;
  warn('init:logLevel', 'the logLevel "$asked" does not exist (${levels.join(', ')}): using $standard.');
  return standard;
}
