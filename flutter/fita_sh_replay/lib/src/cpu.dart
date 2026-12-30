// The time of processor that the current thread has used. By the clock on the wall, a device busy with something else would
// look like a recording that weighs: it would wait for nothing, or stop for that visit.

import 'dart:ffi';
import 'dart:io' show Platform, stdout;
var _said = false;

// struct timespec, of the system's C library
final class _Time extends Struct {
  @Long()
  external int seconds;
  @Long()
  external int nanos;
}

@Native<Int32 Function(Int32, Pointer<_Time>)>(symbol: 'clock_gettime', isLeaf: true)
external int _read(int clock, Pointer<_Time> into);

// CLOCK_THREAD_CPUTIME_ID
final _ofThread = Platform.isIOS || Platform.isMacOS ? 16 : 3;
final _wall = Stopwatch()..start();

/// The time of processor that the current thread has used, in ms. Only the difference between two, in one piece of work
/// without an `await`, says anything.
double cpu() {
  try {
    final time = Struct.create<_Time>();
    if (_read(_ofThread, time.address) == 0) return time.seconds * 1000 + time.nanos / 1e6;
  } catch (e) {
    if (!_said) stdout.writeln('FITA_PACE no cpu clock: $e');
    _said = true;
    // the system does not say
  }
  return _wall.elapsedMicroseconds / 1000;
}
