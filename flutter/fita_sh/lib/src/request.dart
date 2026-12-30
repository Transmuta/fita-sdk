// What `Fita.request` gives the app's HTTP client: the header the request may carry, and where to say how it ended.

/// How a request ended: with an answer, with an error, or because the app gave up.
typedef Outcome = ({int status, Object? error, bool isCancelled});

/// A request of the app, from `Fita.request` to its end. Say how it ended with one of [answered], [failed] and
/// [cancelled]: only the first one counts, and without any of them nothing is measured.
class FitaRequest {
  /// The app's come from `Fita.request`.
  FitaRequest(this.traceparent, this._onEnd);

  /// The `traceparent` header for this request, or `null` when its address is not in `tracePropagationTargets`.
  /// Leave the header alone if the app has already set one.
  final String? traceparent;

  void Function(Outcome outcome)? _onEnd;

  /// The server answered, with this [status]. A 404 is an answer too.
  void answered(int status) => _end((status: status, error: null, isCancelled: false));

  /// There was no answer: the [error] says why (no internet, the name was not found, the secure connection was
  /// refused, the time ran out). It is the error the HTTP client threw, Dio's included.
  void failed(Object error) => _end((status: 0, error: error, isCancelled: false));

  /// The app gave up on the request.
  void cancelled() => _end((status: 0, error: null, isCancelled: true));

  void _end(Outcome outcome) {
    final onEnd = _onEnd;
    _onEnd = null;
    onEnd?.call(outcome);
  }
}
