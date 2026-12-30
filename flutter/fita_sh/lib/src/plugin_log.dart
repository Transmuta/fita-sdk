// The queries that sqflite and drift print when the app asks for them. They write the parameters as Dart does, with no
// quotes (`[ana, 41]`), so nothing in a value says where it ends: what is known is what the library writes after them.
//
// - sqflite's logger: `insert(insert:({db: 1, sql: INSERT …, arguments: [ana, 41], result: 1, sw: 0:00:00.011388}))`;
// - sqflite with `sqfliteLogLevelVerbose`: `[sqflite-3] INSERT … [ana, 41]`;
// - drift's `logStatements`: `Drift: Sent INSERT … with args [ana, 41]`, and `Drift: Executing … in a batch`.

import 'redact.dart';
import 'statement_text.dart';

/// The call of sqflite's logger, up to its statement.
final _call = RegExp(
  r'(?:\w+\()?\w+:?\(\{(?:db: \d+, )?(?:txn: \d+, )?'
  r'(?:method: \w+, arguments: \{(?:operations: \[\{method: \w+, )?)?sql: ',
);

/// Where the values start: the parameters, or the rows that were read.
final _callValues = RegExp(r', (?:arguments: \[|result: (?:\[|\{columns: ))');

/// The end of a statement with no parameters.
final _callResult = RegExp(r', (?:result: |id: \d+)|\}\)');
final _verbose = RegExp(r'\[sqflite-\d+\] ');
const _sent = 'Drift: Sent ';
const _args = ' with args [';
const _batch = 'Drift: Executing BatchedStatements(';
const _batchArgs = 'ArgumentsForBatchedStatement(';

/// The [text] without the values of a query that sqflite or drift logged in it, or `null` when it is not one.
String? hidePluginLog(String text) {
  if (text.contains('sql: ')) {
    final call = _call.firstMatch(text);
    if (call != null) return _hideCall(text, call.end);
  }
  if (text.contains('[sqflite-')) {
    final lead = _verbose.firstMatch(text);
    if (lead != null) return _hideSent(text, lead.end, ' [');
  }
  final sent = text.indexOf(_sent);
  if (sent >= 0) return _hideSent(text, sent + _sent.length, _args);
  final batch = text.indexOf(_batch);
  if (batch < 0) return null;
  final values = Values(text);
  final args = text.indexOf(_batchArgs, batch);
  values.read(batch + _batch.length, args < 0 ? text.length : args, log: true);
  if (args >= 0) values.cover(args + _batchArgs.length, _last(text, ')]) in a batch', args));
  return values.hidden();
}

String _hideCall(String text, int from) {
  final values = Values(text);
  // the end of the call is looked for from its end: a value may have the same words in it
  final took = text.lastIndexOf(', sw: ');
  final call = took < from ? text.length : took;
  final open = _callValues.allMatches(text, from).where((it) => !text.startsWith(']', it.end)).firstOrNull;
  if (open == null || open.start > call) {
    final result = _callResult.firstMatch(text.substring(from, call));
    values.read(from, result == null ? call : from + result.start, log: true);
    return values.hidden();
  }
  values.read(from, open.start, log: true);
  // what closes the values is the last bracket, when the line was not cut
  final isWhole = took >= from || text.trimRight().endsWith('})');
  final close = isWhole ? text.lastIndexOf(']', call - 1) : -1;
  values.cover(open.end, close < open.end ? call : close);
  return values.hidden();
}

/// The bracket right before [end], which closes the values, or [end].
int _bracket(String text, int from, int end) => end > from && text.startsWith(']', end - 1) ? end - 1 : end;

/// The statement at [from] and its parameters, which open at [mark] and go to the end of the text.
String _hideSent(String text, int from, String mark) {
  final values = Values(text);
  var at = from;
  while (true) {
    final open = text.indexOf(mark, at);
    if (open < 0) {
      // a line that is not a query: `[sqflite-3] Inserted id 1`
      if (mark == _args || values.isStatement(from)) {
        values.read(at, text.length, log: true);
      }
      return values.hidden();
    }
    at = values.read(at, open, log: true);
    // the one inside a value is not it
    if (at > open) continue;
    final end = text.trimRight().length;
    // already hidden, and cut
    if (text.substring(open + mark.length, end) == redacted) return values.hidden();
    values.cover(open + mark.length, _bracket(text, open + mark.length, end));
    return values.hidden();
  }
}

int _last(String text, String mark, int from) {
  final at = text.lastIndexOf(mark);
  return at < from ? text.length : at;
}
