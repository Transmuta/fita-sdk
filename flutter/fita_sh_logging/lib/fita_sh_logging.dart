/// The `logging` package going to Fita. Start with [FitaLogging.attach].
library;

import 'dart:async';

import 'package:fita_sh/bridge.dart';
import 'package:logging/logging.dart';

/// Connects a `Logger` (`Logger.root` by default) to Fita, after `Fita.init`.
///
/// ```dart
/// Logger.root.level = Level.INFO;
/// FitaLogging.attach();
/// Logger('shop').info('order 88231 confirmed');
/// ```
///
/// Each `LogRecord` becomes a Fita log at the equivalent level (`FINEST` to `FINE` and `CONFIG` are `debug`,
/// `INFO` is `info`, `WARNING` is `warn`, `SEVERE` and `SHOUT` are `error`), with the logger's name in `logger`
/// and the error, when there is one, in `error` (the type, the message, the stack, the code and what caused it,
/// without any variable's value). The SDK's minimum level applies: in `production`, from `info` up. Redaction runs as in every log, also on the fields of a
/// map used as the message.
abstract final class FitaLogging {
  static StreamSubscription<LogRecord>? _subscription;

  /// Starts sending the records of [logger] (`Logger.root` by default). Calling it again changes the logger,
  /// without sending twice.
  static void attach([Logger? logger]) {
    try {
      unawaited(_subscription?.cancel());
      _subscription = (logger ?? Logger.root).onRecord.listen(handle);
    } catch (_) {
      // a defect here never reaches the app
    }
  }

  /// Stops sending.
  static Future<void> detach() async {
    final s = _subscription;
    _subscription = null;
    await s?.cancel();
  }

  // With a map or a list in place of the text (`log.info({'password': …})`), the object itself goes: in the text that
  // `logging` has already made of it, a password with a comma would only be hidden up to it.
  static Object _message(LogRecord record) {
    final object = record.object;
    return (object is Map || object is Iterable) && '$object' == record.message ? object! : record.message;
  }

  /// Fita's level for the `logging` level.
  static String level(Level level) {
    if (level >= Level.SEVERE) return 'error';
    if (level >= Level.WARNING) return 'warn';
    if (level >= Level.INFO) return 'info';
    return 'debug';
  }

  /// Sends a record. For whoever already listens to `onRecord` and wants to pass it on.
  static void handle(LogRecord record) {
    try {
      final fields = <String, Object?>{};
      final error = record.error;
      final stack = record.stackTrace;
      // the pair that Dart itself uses to carry an error with its stack
      final isError = error is Error || error is Exception;
      if (error != null) fields['error'] = isError && stack != null ? AsyncError(error, stack) : error;
      final name = record.loggerName.isEmpty ? 'logging' : record.loggerName;
      FitaBridge.log(level(record.level), _message(record), fields.isEmpty ? null : fields, name);
    } catch (_) {
      // a defect here never reaches the app
    }
  }
}
