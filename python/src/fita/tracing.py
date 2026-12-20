"""Traces in the Fita SDK, through OpenTelemetry (the ``fita-sh[tracing]`` extra).

::

    import fita
    import fita.tracing

    fita.init()
    fita.tracing.start()
    app = fita.tracing.wsgi(app)   # or fita.tracing.asgi(app): each request becomes a trace

Each request that comes in through WSGI or ASGI and each call that goes out through ``urllib`` becomes a span;
in Django, Flask and FastAPI/Starlette, Fita's integrations (``fita.django``, ``fita.flask``,
``fita.fastapi``) create the request's span, with the route. Inside it, the main package connects the rest:
logs and errors carry the ``trace_id``, and the request's span carries the user (``enduser.id``) and the
variant of each flag looked up (``flag.<name>``), which is what lets Fita compare errors and slowness by
variant.

The OpenTelemetry instrumentations the app has installed (``requests``, ``httpx``, ``urllib3``, psycopg,
SQLAlchemy, Redis…) turn on by themselves in ``start``, with no list; others go in through
``instrumentations``, and ``OTEL_PYTHON_DISABLED_INSTRUMENTATIONS`` turns one off by name.

Sampling (``sample_rate``) decides which traces go, by ``trace_id``, even for one that arrives with a
``traceparent`` already marked as sampled; but a request with an error always goes whole: the spans of an
unsampled trace wait, and all of them go out if any of them had an error.

The spans go out through the main package's queue, key and redaction, without a second network path, and the
SDK's own requests run outside tracing. This module only uses the standard library: without the extra
installed, ``start`` warns and does nothing, and ``wsgi`` and ``asgi`` let the request straight through.
"""

from __future__ import annotations

import sys
from collections.abc import Callable, Iterable, Sequence
from typing import Any

from . import _requests
from ._current import current_client

__all__ = ["Tracing", "asgi", "start", "wsgi"]


class Tracing:
    """Tracing turned on. ``shutdown`` sends the remaining spans and turns it off."""

    def __init__(self, shutdown: Callable[[], None] | None = None) -> None:
        self._shutdown = shutdown

    def shutdown(self) -> None:
        """Sends what is waiting and turns tracing off. Calling it again does nothing."""
        if self._shutdown is not None:
            try:
                self._shutdown()
            except Exception:
                pass
            self._shutdown = None


_started: Tracing | None = None
_warned = False


def start(*, sample_rate: float | None = None, instrumentations: Sequence[Any] | None = None) -> Tracing:
    """Turns tracing on. ``sample_rate`` is the fraction of requests that become traces (``0.1`` = 10%);
    ``FITA_SAMPLE_RATE`` and the ``sample_rate`` of ``fita.init`` win over it, and with none of them it is 1.
    ``instrumentations`` are extra OpenTelemetry instrumentations (objects with
    ``instrument(tracer_provider=...)``); the ones installed in the app turn on by themselves. Calling it again
    returns the same object."""
    global _started, _warned
    if _started is not None:
        return _started
    try:
        from . import _otel
    except ImportError:
        if not _warned:
            _warned = True
            try:
                sys.stderr.write(
                    "[fita] traces need the extra: pip install 'fita-sh[tracing]'. Without it, "
                    "the rest of the SDK works as usual.\n"
                )
            except Exception:
                pass
        return Tracing()
    try:
        stop = _otel.start(sample_rate=sample_rate, instrumentations=list(instrumentations or []))
    except Exception as error:
        try:
            sys.stderr.write(f"[fita] traces did not turn on, and the app carries on: {error}\n")
        except Exception:
            pass
        return Tracing()

    def shutdown() -> None:
        global _started
        stop()
        _started = None

    _started = Tracing(shutdown)
    return _started


def wsgi(app: Callable[..., Iterable[bytes]]) -> Callable[..., Iterable[bytes]]:
    """The WSGI app with each request becoming a server span, and with its duration in the metrics. Without
    tracing on, only the duration."""

    def traced(environ: dict[str, Any], start_response: Callable[..., Any]) -> Iterable[bytes]:
        if _started is None:
            return app(environ, start_response)
        from . import _otel_server

        return _otel_server.wsgi_call(app, environ, start_response)

    def middleware(environ: dict[str, Any], start_response: Callable[..., Any]) -> Iterable[bytes]:
        return _requests.wsgi_call(current_client(), traced, environ, start_response)

    middleware.__wrapped__ = app  # type: ignore[attr-defined]
    return middleware


def asgi(app: Callable[..., Any]) -> Callable[..., Any]:
    """The ASGI app with each request (``http`` and ``websocket``) becoming a server span, with the route when
    the router tells it (Starlette, FastAPI), and with the duration of ``http`` ones in the metrics. Without
    tracing on, only the duration."""

    async def traced(scope: Any, receive: Any, send: Any) -> None:
        if _started is None:
            await app(scope, receive, send)
            return
        from . import _otel_server

        await _otel_server.asgi_call(app, scope, receive, send)

    async def middleware(scope: Any, receive: Any, send: Any) -> None:
        await _requests.asgi_call(current_client(), traced, scope, receive, send)

    middleware.__wrapped__ = app  # type: ignore[attr-defined]
    return middleware
