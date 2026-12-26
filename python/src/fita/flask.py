"""Fita in Flask: automatic, with no code.

``fita.init`` (before creating the app, or through ``fita-run``) connects to Flask's signals when the app
imports it, and they cover every Flask app in the process:

- ``got_request_exception``, which Flask only sends for an error that no ``errorhandler`` handled (the 500):
  the error goes out only once, with the route, even if the app also calls ``fita.capture_error``;
- the scope of each request, from ``request_started`` to its end: the flags looked up go in the request's logs
  and errors, and the user logged in through ``flask_login`` becomes ``with_user`` automatically, only the id
  (``get_id()``). The SDK only reads a user ``flask_login`` has already loaded in the request, and never calls
  ``user_loader`` on its own; ``fita.init(capture_user=False)`` turns this off;
- the duration of each request goes to the metrics (``http.server.request.duration``), by route, method and
  status;
- with traces on (``fita.tracing.start()``), each request becomes a trace, with the route
  (``GET /orders/<int:id>``). If the app already traces Flask with its own OpenTelemetry
  (``FlaskInstrumentor``), its span is the one that counts, and Fita only adds the user and the flags.

The signals only observe: the response, the status code and the app's ``errorhandler`` functions stay as they
were. This module only imports Flask when the app already uses it; the package does not depend on it.
"""

from __future__ import annotations

from collections.abc import Callable
from contextvars import ContextVar
from typing import TYPE_CHECKING, Any

from . import _bridge, _hooks, _requests

if TYPE_CHECKING:
    from ._client import Client

__all__: list[str] = []


class _Request:
    """What a request opened, from ``started`` to ``torn_down``."""

    __slots__ = ("client", "measure", "own", "status", "token", "traced")

    def __init__(self, client: Client, token: Any, traced: Any, measure: _requests.Measure | None) -> None:
        self.client = client
        self.token = token
        self.traced = traced
        self.status: int | None = None
        self.own: Any = None
        self.measure = measure


_current: ContextVar[_Request | None] = ContextVar("fita_flask_request", default=None)


def _user_id() -> str | None:
    """The id of the user ``flask_login`` has already loaded in this request (it keeps the user in
    ``g._login_user`` the first time ``current_user`` is read)."""
    from flask import g

    user = g.get("_login_user")
    if user is None or getattr(user, "is_authenticated", False) is not True:
        return None
    get_id = getattr(user, "get_id", None)
    value = get_id() if callable(get_id) else getattr(user, "id", None)
    return None if value is None else str(value)


def _rule() -> str | None:
    """The route of the current request (``/orders/<int:id>``), without the values."""
    from flask import request

    rule = getattr(request, "url_rule", None)
    text = getattr(rule, "rule", None)
    return text if isinstance(text, str) and text else None


class _Signals:
    """What Fita does on each Flask signal. Flask sends these signals without protection, so nothing here may
    raise in the app's request."""

    def __init__(self, client: Client) -> None:
        self._client = client

    def started(self, sender: Any, **extra: Any) -> None:
        """The request arrived: starts the measurement, opens the trace's span and the scope."""
        client = self._client
        try:
            if not client._enabled:
                return
            from flask import request

            environ = request.environ
            route = _rule()
            measure = _requests.begin(client, environ, request.method)
            _requests.route(environ, route)
            traced = None
            if not getattr(sender, "_is_instrumented_by_opentelemetry", False):
                traced = _bridge.traced(lambda t: t.begin_wsgi(environ))
                if traced is not None and route:
                    _bridge.traced(lambda t: t.route(traced, route))
            token = client._enter_request(
                _user_id, agent=_requests.user_agent(environ), method=request.method, route=lambda: route
            )
            state = _Request(client, token, traced, measure)
            state.own = _current.set(state)
        except Exception:
            pass

    def failed(self, sender: Any, exception: Any = None, **extra: Any) -> None:
        """No ``errorhandler`` handled the error: this is the 500."""
        try:
            if isinstance(exception, BaseException):
                self._client._capture_unhandled(exception, "flask", transaction=_rule())
        except Exception:
            pass

    def finished(self, sender: Any, response: Any = None, **extra: Any) -> None:
        """The response is ready: keeps the status, and the measurement ends when the server closes it."""
        state = self._state()
        if state is None:
            return
        code = getattr(response, "status_code", None)
        state.status = code if isinstance(code, int) else None
        measure, state.measure = state.measure, None
        if measure is None:
            return
        measure.status = state.status
        try:
            _requests.end_with(measure, getattr(response, "_on_close", None))
        except Exception:
            measure.end()

    def torn_down(self, sender: Any, exc: Any = None, **extra: Any) -> None:
        """The end of the request, with a response or without: closes what ``started`` opened."""
        state = self._state()
        if state is None:
            return
        try:
            if state.measure is not None:
                # no response left the app: the error went to the server, which answers 500
                state.measure.status = 500 if isinstance(exc, Exception) else None
                state.measure.end()
            self._client._exit_request(state.token)
            if state.traced is not None:
                error = exc if isinstance(exc, BaseException) else None
                _bridge.traced(lambda t: t.end(state.traced, state.status, error))
        finally:
            try:
                _current.reset(state.own)
            except Exception:
                _current.set(None)

    def _state(self) -> _Request | None:
        """The current request, if this client is the one that opened it."""
        state = _current.get()
        return state if state is not None and state.client is self._client else None


def _connect(client: Client, signals: Any) -> Callable[[], None]:
    """Connects to Flask's signals: called by ``fita.init`` when the app imports Flask."""
    ours = _Signals(client)
    return _hooks.connect_signals(
        (signals.request_started, ours.started),
        (signals.got_request_exception, ours.failed),
        (signals.request_finished, ours.finished),
        (signals.request_tearing_down, ours.torn_down),
    )
