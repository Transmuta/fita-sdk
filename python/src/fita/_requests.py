"""The duration of each request the app receives, as ``http.server.request.duration`` (OpenTelemetry),
through the integrations already in the request, with no need for traces. Throughput comes from the same
metric (how many durations arrived).

**The URL never becomes a label**, only the route (``/orders/<int:id>``): the URL carries the id of each
order, would create one series per request and would take to Fita whatever the user typed in it. Without a
route, the label is not sent.

The measurement lives in the request itself (WSGI's ``environ`` or ASGI's ``scope``). Whoever gets there
first, the outermost layer, measures; the inner ones only report the route, and the request is measured once.
"""

from __future__ import annotations

import functools
import time
from collections.abc import Callable, Iterable, Iterator
from typing import TYPE_CHECKING, Any

from ._metrics import Aggregator, request_labels
from ._routine import is_ignored_path, is_static_asset

if TYPE_CHECKING:
    from ._client import Client
    from ._config import Config

# where the measurement is kept in ``environ`` or ``scope``
_KEY = "fita.request"


class Measure:
    """The measurement of one request. ``end`` counts once. One that nobody ended (the response replaced by
    another along the way, which no server closes) ends when the request leaves memory."""

    __slots__ = ("_client", "_method", "_metrics", "_started", "route", "status")

    def __init__(self, client: Client, metrics: Aggregator, method: object) -> None:
        self._client = client
        self._metrics: Aggregator | None = metrics
        self._started = time.perf_counter()
        self._method = method
        self.route: str | None = None
        self.status: int | None = None

    def end(self) -> None:
        """The response has finished going out: adds up the duration."""
        metrics, self._metrics = self._metrics, None
        if metrics is not None:
            self._client._measured(
                metrics, time.perf_counter() - self._started, request_labels(self._method, self.route, self.status)
            )

    def __del__(self) -> None:
        try:
            self.end()
        except Exception:
            # the interpreter is shutting down
            pass


def is_routine(c: Config, method: object, path: object) -> bool:
    """A request nobody is behind: the health check, the scrape of the metrics or, by default, a static file."""
    return is_ignored_path(path, c.ignored_paths) or (c.ignore_static and is_static_asset(method, path))


def _path(holder: dict[str, Any]) -> str:
    """The path of the request, in WSGI's ``environ`` or in ASGI's ``scope``."""
    if "PATH_INFO" in holder:
        return f"{holder.get('SCRIPT_NAME') or ''}{holder['PATH_INFO']}"
    return str(holder.get("path") or "/")


def user_agent(holder: Any) -> object:
    """The request's ``User-Agent``, as it came."""
    if not isinstance(holder, dict):
        return None
    if "headers" in holder:
        return next((value for name, value in holder["headers"] or () if name.lower() == b"user-agent"), None)
    return holder.get("HTTP_USER_AGENT")


def begin(client: Client, holder: Any, method: object) -> Measure | None:
    """Starts measuring the request of ``holder``, or ``None`` if there is nothing to measure (turned off, or
    an outer layer is already measuring, or nobody is behind the request)."""
    metrics = client._request_metrics
    c = client._config
    if metrics is None or c is None or not isinstance(holder, dict):
        return None
    current = holder.get(_KEY)
    if isinstance(current, Measure) and current._metrics is not None:
        return None
    if is_routine(c, method, _path(holder)):
        return None
    measure = holder[_KEY] = Measure(client, metrics, method)
    return measure


def route(holder: Any, found: str | None) -> None:
    """The route the framework found, for the request's measurement, whoever it belongs to."""
    if found and isinstance(holder, dict):
        measure = holder.get(_KEY)
        if isinstance(measure, Measure):
            measure.route = found


class Closer:
    """What the framework's response calls on closing, with the body already sent: ends its measurements.
    A response the app keeps and returns again has only one of these, so its list does not grow."""

    def __init__(self) -> None:
        self._pending: list[Measure] = []

    def __call__(self) -> None:
        pending, self._pending = self._pending, []
        for measure in pending:
            measure.end()

    def __reduce__(self) -> Any:
        # a response kept in a cache takes its functions along: this one comes back as a no-op
        return functools.partial, (bool,)


def end_with(measure: Measure, closers: Any) -> None:
    """Ends the measurement when the response closes. ``closers`` is the list of functions it calls; without
    the list (another version of the framework), ends right away."""
    if not isinstance(closers, list):
        measure.end()
        return
    closer = next((c for c in closers if isinstance(c, Closer)), None)
    if closer is None:
        closer = Closer()
        closers.append(closer)
    closer._pending.append(measure)


def watch_loop() -> None:
    """The errors of the tasks on the loop serving requests, when it is not from the standard library.
    ``asyncio`` is only imported here, in an async request, which already uses it."""
    try:
        from . import _asyncio

        _asyncio.on_loop()
    except Exception:
        pass


def status_code(status: object) -> int | None:
    """The number in the WSGI ``status`` (``"404 Not Found"``)."""
    try:
        return int(str(status).split(" ", 1)[0])
    except Exception:
        return None


# ----- WSGI and ASGI without a framework -----


class _Body:
    """A body generated piece by piece: the measurement ends when it runs out or when the server closes it."""

    def __init__(self, result: Iterable[bytes], measure: Measure) -> None:
        self._result = result
        self._measure = measure

    def __iter__(self) -> Iterator[bytes]:
        try:
            yield from self._result
        finally:
            self._measure.end()

    def close(self) -> None:
        try:
            close = getattr(self._result, "close", None)
            if close is not None:
                close()
        finally:
            self._measure.end()


def wsgi_call(
    client: Client, app: Callable[..., Iterable[bytes]], environ: Any, start_response: Callable[..., Any]
) -> Iterable[bytes]:
    """Serves a WSGI request measuring its duration, until the server finishes sending the body."""
    measure = begin(client, environ, environ.get("REQUEST_METHOD") if isinstance(environ, dict) else None)
    if measure is None:
        return app(environ, start_response)

    def measured_start_response(status: Any, *args: Any, **kwargs: Any) -> Any:
        code = status_code(status)
        if code is not None:
            measure.status = code
        return start_response(status, *args, **kwargs)

    try:
        result = app(environ, measured_start_response)
    except BaseException as error:
        if isinstance(error, Exception):
            # the server is the one answering, and it answers 500
            measure.status = 500
        measure.end()
        raise
    # A response that is already complete (a list) and a file the server sends through the system go on as they
    # came: that is where the server gets content-length and sendfile from.
    wrapper = environ.get("wsgi.file_wrapper")
    if hasattr(result, "__len__") or (isinstance(wrapper, type) and isinstance(result, wrapper)):
        measure.end()
        return result
    return _Body(result, measure)


def asgi_route(scope: Any) -> str | None:
    """The route found by Starlette's (and FastAPI's) router: ``/orders/{id}``. In FastAPI, the route of an
    ``include_router(prefix=...)`` is only complete in the context it keeps in ``scope``. In an app mounted in
    another (``app.mount``), it is the inner app's, without the prefix."""
    if not isinstance(scope, dict):
        return None
    fastapi = scope.get("fastapi")
    effective = fastapi.get("effective_route_context") if isinstance(fastapi, dict) else None
    for found in (effective, scope.get("route")):
        for name in ("path_format", "path"):
            try:
                value = getattr(found, name, None)
            except Exception:
                # an app's router with a property that raises
                continue
            if isinstance(value, str) and value:
                return value
    return None


async def _lifespan_call(client: Client, app: Callable[..., Any], scope: Any, receive: Any, send: Any) -> None:
    """The startup and the end of the ASGI server: at the end, sends what is left."""

    async def ending_send(message: Any) -> None:
        if isinstance(message, dict) and message.get("type") in (
            "lifespan.shutdown.complete",
            "lifespan.shutdown.failed",
        ):
            # no more requests are served: waiting here does not hold up anyone's app
            client._server_ending()
        await send(message)

    await app(scope, receive, ending_send)


async def asgi_call(client: Client, app: Callable[..., Any], scope: Any, receive: Any, send: Any) -> None:
    """Serves an ASGI request measuring its duration, until the response finishes going out."""
    kind = scope.get("type") if isinstance(scope, dict) else None
    if kind == "lifespan":
        await _lifespan_call(client, app, scope, receive, send)
        return
    measure = begin(client, scope, scope.get("method")) if kind == "http" else None
    if measure is None:
        await app(scope, receive, send)
        return
    gone = False

    async def measured_receive() -> Any:
        nonlocal gone
        message = await receive()
        if measure.status is None and isinstance(message, dict) and message.get("type") == "http.disconnect":
            # the client gave up before the response: whatever the app still answers reaches nobody
            gone = True
        return message

    async def measured_send(message: Any) -> None:
        kind = message.get("type") if isinstance(message, dict) else None
        if kind == "http.response.start" and not gone:
            status = message.get("status")
            measure.status = int(status) if isinstance(status, int) else None
        await send(message)
        if kind == "http.response.body" and not message.get("more_body"):
            # what the app still does after the response (background tasks) is not part of its duration
            finish()

    def finish() -> None:
        route(scope, asgi_route(scope))
        measure.end()

    try:
        await app(scope, measured_receive, measured_send)
    except Exception:
        if measure.status is None and not gone:
            measure.status = 500
        raise
    finally:
        finish()
