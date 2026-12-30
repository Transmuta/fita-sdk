// The spans of the device (`contract/device_spans.json`): how the app started, the screen until its first drawing and
// the request, also the one that never reached the server. Each is a trace of its own, and the id of its span starts
// with the device's mark: it is how Fita knows that the server's entry span is a root. Without the mark, the request
// disappears from the request list.
//
// What goes is decided at the end of each one: with consent, the ones sampled by the trace's id (`contract/traces.json`,
// the same cut as the server) and, always, the failed request. Until Fita says how much to send, the first ones wait in
// memory.

import 'dart:convert';

import 'addresses.dart';
import 'ids.dart';
import 'text.dart';

// The mark in the id of a span created on a device (contract/browser.json).
const _deviceMark = 'f17af17a';

/// How many wait in memory for Fita's answer.
const _maxHeld = 30;

/// The ids of a span, a trace of its own.
typedef SpanIds = ({String traceId, String spanId});

/// New ids, with the device's mark.
SpanIds newIds() => (traceId: hex(16), spanId: '$_deviceMark${hex(4)}');

/// The `traceparent` header with these [ids].
String headerOf(SpanIds ids) => '00-${ids.traceId}-${ids.spanId}-01';

/// Whether the trace is sampled at this [rate]: its last 52 bits as a number, under the rate.
bool isSampled(String traceId, double rate) {
  if (rate >= 1) return true;
  if (!(rate > 0)) return false;
  final tail = int.tryParse(traceId.substring(traceId.length - 13), radix: 16);
  return tail != null && tail / (1 << 52) < rate;
}

/// Something that happened in the app, already without what cannot leave the device.
class Span {
  Span._(this.name, this.startMs, Duration took, this.attributes, {this.isError = false})
    : took = took.isNegative ? Duration.zero : took;

  /// The app opened: [startMs] is when, in ms since 1970, and [took], how long until its first drawing.
  factory Span.start({required bool cold, required int startMs, required Duration took, required String sessionId}) {
    final kind = cold ? 'cold' : 'warm';
    return Span._('app.start $kind', startMs, took, {
      'fita.action': 'app.start',
      'fita.start': kind,
      'session.id': sessionId,
    });
  }

  /// A screen until its first drawing, or `null` without a name.
  static Span? screen(String name, {required int startMs, required Duration took, required String sessionId}) {
    final page = screenTemplate(name);
    if (page.isEmpty) return null;
    return Span._('screen $page', startMs, took, {'fita.action': 'screen', 'fita.page': page, 'session.id': sessionId});
  }

  /// A request, with the [screen] it left from, and its [status] or the [failure] in its place. `null` for an address
  /// that is not HTTP.
  static Span? request(
    String method,
    String url, {
    required String? screen,
    required int startMs,
    required Duration took,
    required String sessionId,
    int status = 0,
    String? failure,
  }) {
    final address = cleanAddress(url);
    if (address == null) return null;
    final page = screenTemplate(screen);
    final reason = status > 0 ? null : failure ?? 'network';
    return Span._('$method ${address.path}', startMs, took, {
      'fita.action': 'request',
      if (page.isNotEmpty) 'fita.page': page,
      'http.request.method': method,
      'url.full': address.url,
      if (status > 0) 'http.response.status_code': status,
      'error.type': ?reason,
      'session.id': sessionId,
    }, isError: status >= 500 || (reason != null && reason != 'abort'));
  }

  /// `GET /v1/cart`.
  final String name;

  /// When it began, by the device's clock, in ms since 1970.
  final int startMs;

  /// How long it took, by a clock that never goes back.
  final Duration took;

  /// Texts and whole numbers.
  final Map<String, Object?> attributes;

  /// A failed request: it goes whatever the sampling says.
  final bool isError;

  /// The span as OTLP in JSON. The texts are the ones left by the redaction ([clean]); the ids, the times and whether
  /// it failed are the SDK's own.
  List<int> toOtlp(Map<String, Object?> clean, SpanIds ids) {
    final start = startMs * 1000;
    final left = clean['attributes'];
    return encodeJson({
      'traceId': ids.traceId,
      'spanId': ids.spanId,
      'parentSpanId': '',
      'name': '${clean['name'] ?? ''}',
      'kind': attributes['fita.action'] == 'request' ? 3 : 1,
      'startTimeUnixNano': '${start}000',
      'endTimeUnixNano': '${start + took.inMicroseconds}000',
      'attributes': _pairs(left is Map<String, Object?> ? left : const {}),
      if (isError) 'status': {'code': 2},
    });
  }
}

List<Object?> _pairs(Map<String, Object?> values) => [
  for (final MapEntry(:key, :value) in values.entries)
    if (value != null && value != '')
      // OTLP writes a whole number as text
      {
        'key': key,
        'value': value is int ? {'intValue': '$value'} : {'stringValue': '$value'},
      },
];

/// What goes around the spans of a request, with the app on top: the text before them and the one after.
({List<int> before, List<int> after}) otlpEnvelope(Map<String, Object?> resource) => (
  before: [
    ...utf8.encode('{"resourceSpans":[{"resource":{"attributes":'),
    ...encodeJson(_pairs(resource)),
    ...utf8.encode('},"scopeSpans":[{"spans":['),
  ],
  after: utf8.encode(']}]}]}'),
);

/// Who decides which spans go.
class Tracer {
  /// [isAllowed] is the consent, and [send] puts in the queue one that goes.
  Tracer({required bool Function() isAllowed, required void Function(SpanIds ids, Span span) send})
    : _isAllowed = isAllowed,
      _send = send;

  final bool Function() _isAllowed;
  final void Function(SpanIds ids, Span span) _send;

  // the fraction, from Fita; null while it has not answered
  double? _rate;
  bool _stopped = false;
  List<(SpanIds, Span)> _held = [];

  /// Whether what happens now is worth measuring: not without consent, turned off or at a rate of 0.
  bool get measures => !_stopped && _rate != 0 && _isAllowed();

  /// Fita answered how much to send: what was waiting goes, or is thrown away.
  set rate(double rate) {
    if (_stopped) return;
    _rate = rate;
    final waiting = _held;
    _held = [];
    for (final (ids, span) in waiting) {
      _decide(ids, span);
    }
  }

  /// Off until the app is opened again.
  void stop() {
    _stopped = true;
    drop();
  }

  /// Throws away what was waiting.
  void drop() => _held = [];

  /// One that ended just now. A request brings the [ids] its header went with.
  void add(Span? span, [SpanIds? ids]) {
    if (span != null && measures) _decide(ids ?? newIds(), span);
  }

  void _decide(SpanIds ids, Span span) {
    final rate = _rate;
    if (rate == null) {
      if (_held.length < _maxHeld) _held.add((ids, span));
    } else if (rate > 0 && (span.isError || isSampled(ids.traceId, rate))) {
      _send(ids, span);
    }
  }
}
