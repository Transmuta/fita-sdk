// A line the app printed as JSON (`contract/log-lines.json`): the object becomes a log with its own level and fields.
// Structured loggers print one object per line, and without this the whole JSON was the message: no field could be
// filtered, and a `"severity":"warning"` arrived as `info`.

import 'dart:convert';

import 'safe.dart';

/// Lines over this stay as text, unread: reading is paid in the app's process, inside its `print`.
const maxLineBytes = 65536;

/// The names of the message, in order.
const messageNames = ['message', 'msg', '@m', 'short_message'];

/// The names of the level, in order.
const levelNames = ['level', 'severity', 'lvl', 'levelname', 'loglevel', '@l', 'log.level'];

/// The names of the time, which leave the fields: the log already has its own.
const timeNames = ['timestamp', 'time', 'ts', '@t', '@timestamp'];

/// Fita's level for each logger's level name.
const levelOfName = {
  'debug': 'debug', 'dbug': 'debug', 'trace': 'debug', 'verbose': 'debug', 'silly': 'debug', //
  'fine': 'debug', 'finer': 'debug', 'finest': 'debug',
  'info': 'info', 'information': 'info', 'informational': 'info', 'notice': 'info', 'http': 'info', //
  'log': 'info', 'config': 'info',
  'warn': 'warn', 'warning': 'warn',
  'error': 'error', 'eror': 'error', 'err': 'error', 'severe': 'error', 'fatal': 'error', //
  'panic': 'error', 'dpanic': 'error', 'crit': 'error', 'critical': 'error', 'alert': 'error', //
  'emerg': 'error', 'emergency': 'error',
};

final _envelope = {...messageNames, ...levelNames, ...timeNames};

/// The log in a JSON line, or `null` when the line is not one (it stays as text). [level] is the one the line came
/// with, used when the object does not say its own.
({String message, String level, Map<String, Object?> fields})? readLogLine(String line, String level) {
  if (line.length > maxLineBytes) return null;
  final text = line.trim();
  if (!text.startsWith('{') || !text.endsWith('}')) return null;
  final record = attempt<Object?>(() => utf8.encode(text).length > maxLineBytes ? null : jsonDecode(text), null);
  if (record is! Map<String, Object?>) return null;
  return (
    message: messageNames.map((n) => record[n]).whereType<String>().where((t) => t.isNotEmpty).firstOrNull ?? text,
    level: levelNames.map((n) => _levelOf(record[n])).nonNulls.firstOrNull ?? level,
    fields: {
      for (final MapEntry(key: name, :value) in record.entries)
        if (!_envelope.contains(name)) name: value,
    },
  );
}

// by name, or by pino's number
String? _levelOf(Object? raw) => switch (raw) {
  num() when raw.isFinite =>
    raw >= 50
        ? 'error'
        : raw >= 40
        ? 'warn'
        : raw >= 30
        ? 'info'
        : 'debug',
  String() => levelOfName[raw.toLowerCase()],
  _ => null,
};
