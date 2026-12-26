"""The app's outgoing requests as breadcrumbs: the method, the address without what can be a secret, and the
status. ``urllib``, ``requests``, ``urllib3`` and ``boto3`` go through the standard library's ``http.client``;
``httpx`` and ``aiohttp`` have connections of their own. The SDK only watches: the request, the response and the
error stay as they were.
"""

from __future__ import annotations

import functools
from collections.abc import Callable
from typing import Any

from . import _bridge
from ._hooks import when_imported
from ._trail import Trail, answered, clean_url

_DEFAULT_PORTS = {"http": 80, "https": 443}


class Steps:
    """Writes each request that starts on the trail of whoever made it. ``trail`` finds it."""

    def __init__(self, trail: Callable[[], Trail | None], full_paths: bool) -> None:
        self._trail = trail
        self._full_paths = full_paths

    def begin(self, method: object, url: object) -> dict[str, Any] | None:
        """A request that starts. ``None`` when there is no trail, or when it is one of the SDK's own."""
        if getattr(_bridge.own, "sending", False):
            return None
        try:
            trail = self._trail()
            return trail.http(str(method).upper(), clean_url(str(url), self._full_paths)) if trail else None
        except Exception:
            return None

    def install(self) -> Callable[[], None]:
        """Starts watching. Returns the function that stops."""
        undo: list[Callable[[], None]] = []

        def wire(name: str, watch: Callable[[Any], Callable[[], None]]) -> None:
            undo.append(when_imported(name, lambda module: undo.append(watch(module))))

        wire("http.client", self._http_client)
        wire("httpx", self._httpx)
        wire("aiohttp", self._aiohttp)

        def stop() -> None:
            for step in undo:
                step()

        return stop

    def _http_client(self, module: Any) -> Callable[[], None]:
        connection = module.HTTPConnection
        secure = getattr(module, "HTTPSConnection", ())
        # by client: the wrapper of one already closed may still be underneath, and it knows no step
        mine = f"_fita_step_{id(self)}"

        def around_put(original: Any) -> Any:
            def putrequest(conn: Any, method: Any, url: Any, *args: Any, **kwargs: Any) -> Any:
                setattr(conn, mine, self.begin(method, _address(conn, url, secure)))
                return original(conn, method, url, *args, **kwargs)

            return putrequest

        def around_get(original: Any) -> Any:
            def getresponse(conn: Any, *args: Any, **kwargs: Any) -> Any:
                response = original(conn, *args, **kwargs)
                _answer(getattr(conn, mine, None), getattr(response, "status", None))
                return response

            return getresponse

        return _wrap((connection, "putrequest", around_put), (connection, "getresponse", around_get))

    def _httpx(self, module: Any) -> Callable[[], None]:
        def around(original: Any) -> Any:
            def handle_request(transport: Any, request: Any) -> Any:
                step = self.begin(request.method, request.url)
                response = original(transport, request)
                _answer(step, getattr(response, "status_code", None))
                return response

            return handle_request

        def around_async(original: Any) -> Any:
            async def handle_async_request(transport: Any, request: Any) -> Any:
                step = self.begin(request.method, request.url)
                response = await original(transport, request)
                _answer(step, getattr(response, "status_code", None))
                return response

            return handle_async_request

        return _wrap(
            (module.HTTPTransport, "handle_request", around),
            (module.AsyncHTTPTransport, "handle_async_request", around_async),
        )

    def _aiohttp(self, module: Any) -> Callable[[], None]:
        def around(original: Any) -> Any:
            async def _request(session: Any, method: Any, url: Any, *args: Any, **kwargs: Any) -> Any:
                step = self.begin(method, _joined(session, url))
                response = await original(session, method, url, *args, **kwargs)
                _answer(step, getattr(response, "status", None))
                return response

            return _request

        return _wrap((module.ClientSession, "_request", around))


def _answer(step: dict[str, Any] | None, status: object) -> None:
    if step is not None:
        answered(step, status)


def _address(conn: Any, url: Any, secure: Any) -> str:
    """The URL of an ``http.client`` request, which only knows the path: the rest is the connection's, or the
    tunnel's behind a proxy."""
    text = str(url)
    if "://" in text:
        return text
    scheme = "https" if isinstance(conn, secure) else "http"
    host, port = getattr(conn, "_tunnel_host", None), getattr(conn, "_tunnel_port", None)
    if not host:
        host, port = getattr(conn, "host", ""), getattr(conn, "port", None)
    host = f"[{host}]" if ":" in str(host) and not str(host).startswith("[") else host
    where = host if port is None or port == _DEFAULT_PORTS[scheme] else f"{host}:{port}"
    return f"{scheme}://{where}{text}"


def _joined(session: Any, url: Any) -> Any:
    """The address of an ``aiohttp`` request, which may be relative to the session's."""
    try:
        return session._build_url(url)
    except Exception:
        return url


def _wrap(*methods: tuple[Any, str, Callable[[Any], Any]]) -> Callable[[], None]:
    """Puts each method inside another one. Returns the function that takes them out."""
    done = []
    for owner, name, around in methods:
        original = getattr(owner, name)
        wrapper = functools.wraps(original)(around(original))
        setattr(owner, name, wrapper)
        done.append((owner, name, original, wrapper))

    def undo() -> None:
        for owner, name, original, wrapper in done:
            # if another library wrapped ours, the method stays: removing ours would remove theirs
            if getattr(owner, name) is wrapper:
                setattr(owner, name, original)

    return undo
