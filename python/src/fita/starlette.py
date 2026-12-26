"""Fita in Starlette (and in FastAPI, which is built on it): an ASGI middleware.

::

    from fita.starlette import FitaMiddleware   # or fita.fastapi

    app.add_middleware(FitaMiddleware)

With it:

- an error that escapes the route (the 500) goes out only once, with the route (``/orders/{id}``), even if the
  app also calls ``fita.capture_error``. What the app handles (``HTTPException``, an ``exception_handler`` for
  the type of the error) is not an error;
- each request has its own scope: the flags looked up during the request go in its logs and errors, and the
  user from ``AuthenticationMiddleware`` (``request.user``) becomes ``with_user`` automatically, only the id. A
  user the app finds through a FastAPI dependency (``Depends``) does not go through Starlette: there, use
  ``with fita.with_user(user.id):`` in the route. ``fita.init(capture_user=False)`` turns the automatic user
  off;
- the duration of each request goes to the metrics (``http.server.request.duration``), by route, method and
  status;
- with traces on (``fita.tracing.start()``), each request becomes a trace, with the route, the user and the
  flags on the span;
- errors of ``asyncio`` tasks are also sent when the loop is ``uvloop`` (on the standard library's loops, they
  are already sent from ``fita.init`` on).

The middleware does not change the response, the status code or the app's error handling: the error goes on to
Starlette after being recorded. It is pure ASGI, and imports neither Starlette nor FastAPI.
"""

from __future__ import annotations

from typing import Any

from . import _requests
from ._current import current_client

__all__ = ["FitaMiddleware"]


def _user_id(scope: Any) -> str | None:
    """The id of the user from ``AuthenticationMiddleware`` (``scope["user"]``), if they are logged in."""
    user = scope.get("user") if isinstance(scope, dict) else None
    if user is None or getattr(user, "is_authenticated", False) is not True:
        return None
    for name in ("identity", "id", "pk", "username"):
        try:
            value = getattr(user, name)
        except Exception:
            continue
        if value is not None and value != "" and not callable(value):
            return str(value)
    return None


class FitaMiddleware:
    """Fita's ASGI middleware. ``client`` is for tests: without it, the one from ``fita.init`` is used."""

    def __init__(self, app: Any, client: Any = None) -> None:
        from . import tracing

        self.app = app
        self._client = client
        self._traced = tracing.asgi(self._inner)

    def _current(self) -> Any:
        return self._client if self._client is not None else current_client()

    async def __call__(self, scope: Any, receive: Any, send: Any) -> None:
        client = self._current()
        if client._enabled and isinstance(scope, dict) and scope.get("type") == "lifespan":
            await _requests.asgi_call(client, self.app, scope, receive, send)
            return
        if not isinstance(scope, dict) or scope.get("type") not in ("http", "websocket") or not client._enabled:
            await self.app(scope, receive, send)
            return
        _requests.watch_loop()
        await _requests.asgi_call(client, self._traced, scope, receive, send)

    async def _inner(self, scope: Any, receive: Any, send: Any) -> None:
        client = self._current()
        token = client._enter_request(
            lambda: _user_id(scope),
            agent=_requests.user_agent(scope),
            method=scope.get("method"),
            route=lambda: _requests.asgi_route(scope),
        )
        left: BaseException | None = None
        try:
            await self.app(scope, receive, send)
        except BaseException as error:
            left = error
            if isinstance(error, Exception):
                client._capture_unhandled(error, "starlette", transaction=_requests.asgi_route(scope))
            raise
        finally:
            client._exit_request(token, left)
