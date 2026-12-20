"""The server span of each request, on WSGI and ASGI, with the caller's ``traceparent``.

Django and Flask open and close the span (``begin_wsgi``, ``set_route`` and ``finish``); Starlette, FastAPI
and an app without a framework go through ``wsgi_call`` and ``asgi_call``. A defect here never brings a request
down: without the span, the app serves it just the same.
"""

from __future__ import annotations

from collections.abc import Callable, Iterable, Iterator
from typing import Any

from opentelemetry import context as otel_context
from opentelemetry import propagate, trace
from opentelemetry.propagators.textmap import Getter
from opentelemetry.trace import SpanKind

from ._otel_spans import State, activate, active_for_server, end, fail, host_port, mark_status
from ._requests import asgi_route, status_code


class Request:
    """A traced request: the span and the context that became active."""

    __slots__ = ("method", "span", "token")

    def __init__(self, span: Any, token: Any, method: str) -> None:
        self.span = span
        self.token = token
        self.method = method


def begin_wsgi(environ: Any) -> Request | None:
    """Opens a request's span, from the ``environ`` (or Django's ``request.META``), and leaves it active.
    ``None`` when there is nothing to trace."""
    return _begin(_wsgi_span, environ)


def _begin_asgi(scope: Any) -> Request | None:
    """The same, from the ASGI ``scope``."""
    return _begin(_asgi_span, scope)


def _begin(start: Callable[[State, dict[str, Any]], trace.Span], source: Any) -> Request | None:
    state = active_for_server()
    if state is None or not isinstance(source, dict):
        return None
    try:
        span = start(state, source)
    except Exception:
        return None
    try:
        token = activate(span)
    except Exception:
        end(span)
        return None
    name = getattr(span, "name", None)
    return Request(span, token, name if isinstance(name, str) else "")


def set_route(request: Any, route: str | None) -> None:
    """The request's route: the span name (``GET /orders/{id}``) and ``http.route``."""
    if not isinstance(request, Request) or not isinstance(route, str) or not route:
        return
    try:
        request.span.set_attribute("http.route", route)
        request.span.update_name(f"{request.method} {route}")
    except Exception:
        pass


def finish(request: Any, status: int | None, error: BaseException | None) -> None:
    """Closes the span, with the response status or the error."""
    if not isinstance(request, Request):
        return
    try:
        if isinstance(error, Exception):
            fail(request.span, error)
            if status is None:
                status = 500
        if isinstance(status, int):
            mark_status(request.span, status, 500)
    except Exception:
        pass
    try:
        otel_context.detach(request.token)
    except Exception:
        pass
    end(request.span)


# ----- WSGI -----


class _EnvironGetter(Getter[dict[str, Any]]):
    """The ``traceparent`` that arrives on WSGI: ``HTTP_TRACEPARENT`` in ``environ``."""

    def get(self, carrier: dict[str, Any], key: str) -> list[str] | None:
        value = carrier.get("HTTP_" + key.upper().replace("-", "_"))
        return [value] if isinstance(value, str) else None

    def keys(self, carrier: dict[str, Any]) -> list[str]:
        return [k[5:].lower().replace("_", "-") for k in carrier if isinstance(k, str) and k.startswith("HTTP_")]


_ENVIRON_GETTER = _EnvironGetter()


def _wsgi_span(state: State, environ: dict[str, Any]) -> trace.Span:
    parent = propagate.extract(environ, getter=_ENVIRON_GETTER)
    method = str(environ.get("REQUEST_METHOD") or "GET")
    attrs: dict[str, Any] = {
        "http.request.method": method,
        "url.path": (str(environ.get("SCRIPT_NAME") or "") + str(environ.get("PATH_INFO") or "")) or "/",
        "url.scheme": str(environ.get("wsgi.url_scheme") or "http"),
    }
    query = environ.get("QUERY_STRING")
    if query:
        attrs["url.query"] = str(query)
    host = environ.get("HTTP_HOST") or environ.get("SERVER_NAME")
    if host:
        address, port = host_port(str(host))
        attrs["server.address"] = address
        if port is None and environ.get("SERVER_PORT"):
            try:
                port = int(environ["SERVER_PORT"])
            except (TypeError, ValueError):
                port = None
        if port is not None:
            attrs["server.port"] = port
    if environ.get("REMOTE_ADDR"):
        attrs["client.address"] = str(environ["REMOTE_ADDR"])
    if environ.get("HTTP_USER_AGENT"):
        attrs["user_agent.original"] = str(environ["HTTP_USER_AGENT"])
    protocol = str(environ.get("SERVER_PROTOCOL") or "")
    if protocol.startswith("HTTP/"):
        attrs["network.protocol.version"] = protocol[5:]
    return state.tracer.start_span(method, context=parent, kind=SpanKind.SERVER, attributes=attrs)


class _Body:
    """The body of the WSGI response: the span stays active while the app generates the body, and ends on
    ``close`` (or at the end of the body)."""

    def __init__(self, result: Iterable[bytes], span: Any) -> None:
        self._result = result
        self._iterator: Iterator[bytes] | None = None
        self._span = span

    def __iter__(self) -> _Body:
        return self

    def __next__(self) -> bytes:
        token = activate(self._span)
        try:
            if self._iterator is None:
                self._iterator = iter(self._result)
            return next(self._iterator)
        except StopIteration:
            end(self._span)
            raise
        except BaseException as error:
            fail(self._span, error)
            end(self._span)
            raise
        finally:
            otel_context.detach(token)

    def close(self) -> None:
        try:
            close = getattr(self._result, "close", None)
            if close is not None:
                close()
        finally:
            end(self._span)


def wsgi_call(
    app: Callable[..., Iterable[bytes]], environ: dict[str, Any], start_response: Callable[..., Any]
) -> Iterable[bytes]:
    """Serves a WSGI request inside a span."""
    request = begin_wsgi(environ)
    if request is None:
        return app(environ, start_response)
    span = request.span

    def traced_start_response(status: str, headers: Any, *args: Any) -> Any:
        code = status_code(status)
        if code is not None:
            mark_status(span, code, 500)
        return start_response(status, headers, *args)

    try:
        result = app(environ, traced_start_response)
    except BaseException as error:
        fail(span, error)
        end(span)
        raise
    finally:
        otel_context.detach(request.token)
    return _Body(result, span)


# ----- ASGI -----


class _AsgiGetter(Getter[dict[str, Any]]):
    """The ``traceparent`` that arrives on ASGI: in the ``headers`` of ``scope``, as bytes."""

    def get(self, carrier: dict[str, Any], key: str) -> list[str] | None:
        wanted = key.lower().encode("latin-1")
        values = [
            v.decode("latin-1")
            for k, v in carrier.get("headers") or ()
            if isinstance(k, bytes) and isinstance(v, bytes) and k.lower() == wanted
        ]
        return values or None

    def keys(self, carrier: dict[str, Any]) -> list[str]:
        return [k.decode("latin-1").lower() for k, _ in carrier.get("headers") or () if isinstance(k, bytes)]


_ASGI_GETTER = _AsgiGetter()


def _header(scope: dict[str, Any], name: str) -> str | None:
    values = _ASGI_GETTER.get(scope, name)
    return values[0] if values else None


def _asgi_span(state: State, scope: dict[str, Any]) -> trace.Span:
    parent = propagate.extract(scope, getter=_ASGI_GETTER)
    method = str(scope.get("method") or "GET")
    attrs: dict[str, Any] = {
        "http.request.method": method,
        "url.path": str(scope.get("path") or "/"),
        "url.scheme": str(scope.get("scheme") or "http"),
    }
    query = scope.get("query_string")
    if isinstance(query, bytes) and query:
        attrs["url.query"] = query.decode("latin-1")
    host = _header(scope, "host")
    server = scope.get("server")
    if host:
        address, port = host_port(host)
        attrs["server.address"] = address
        if port is None and isinstance(server, (list, tuple)) and len(server) == 2 and isinstance(server[1], int):
            port = server[1]
        if port is not None:
            attrs["server.port"] = port
    elif isinstance(server, (list, tuple)) and len(server) == 2:
        attrs["server.address"] = str(server[0])
        if isinstance(server[1], int):
            attrs["server.port"] = server[1]
    client = scope.get("client")
    if isinstance(client, (list, tuple)) and client:
        attrs["client.address"] = str(client[0])
    agent = _header(scope, "user-agent")
    if agent:
        attrs["user_agent.original"] = agent
    if scope.get("http_version"):
        attrs["network.protocol.version"] = str(scope["http_version"])
    return state.tracer.start_span(method, context=parent, kind=SpanKind.SERVER, attributes=attrs)


async def asgi_call(app: Callable[..., Any], scope: dict[str, Any], receive: Any, send: Any) -> None:
    """Serves an ASGI request (``http`` or ``websocket``) inside a span, with the route found by the
    router."""
    known = isinstance(scope, dict) and scope.get("type") in ("http", "websocket")
    request = _begin_asgi(scope) if known else None
    if request is None:
        await app(scope, receive, send)
        return
    status: int | None = None

    async def traced_send(message: Any) -> None:
        nonlocal status
        if status is None and isinstance(message, dict) and message.get("type") == "http.response.start":
            code = message.get("status")
            status = code if isinstance(code, int) else None
        await send(message)

    error: BaseException | None = None
    try:
        await app(scope, receive, traced_send)
    except BaseException as e:
        error = e
        raise
    finally:
        set_route(request, asgi_route(scope))
        finish(request, status, error)
