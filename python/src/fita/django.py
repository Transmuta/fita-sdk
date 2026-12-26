"""Fita in Django.

The 500 goes by itself: ``fita.init`` (in ``settings.py``, or through ``fita-run``) connects to Django's
``got_request_exception`` signal, which Django only sends for an error that becomes a 500 (a 404, 403 or 400
is not an app error). The error goes out only once, with the route, even if the app also calls
``fita.capture_error``.

The user and the trace need the middleware, first in the list::

    MIDDLEWARE = [
        "fita.django.FitaMiddleware",
        ...
    ]

With it, each request has its own scope: the flags looked up during the request go in its logs and errors, and
the logged-in user (the ``request.user`` of ``AuthenticationMiddleware``, or the one Django REST framework
authenticated) becomes ``with_user`` automatically, only the id (``pk``). The SDK only reads a user the app has
already loaded: it never queries the database on its own, and ``fita.init(capture_user=False)`` turns this
off. With traces on (``fita.tracing.start()``), each request becomes a trace, with the route
(``GET /orders/<int:id>/``), the user and the flags on the span. And the duration of each one goes to the
metrics (``http.server.request.duration``), by route, method and status, whether traces are on or not.

The middleware works with WSGI and ASGI, and does not change the response: the status code, the headers and
the order of the other middlewares stay as they were. This module only imports Django when the app already
uses it; the package does not depend on it.
"""

from __future__ import annotations

import sys
from collections.abc import Callable
from typing import TYPE_CHECKING, Any

from . import _bridge, _requests
from ._current import current_client

if TYPE_CHECKING:
    from ._client import Client

__all__ = ["FitaMiddleware"]


def _route(request: Any) -> str | None:
    """The route in ``urls.py`` that served the request (``/orders/<int:id>/``), without the values."""
    try:
        match = getattr(request, "resolver_match", None)
        route = getattr(match, "route", None)
    except Exception:
        return None
    if not isinstance(route, str) or not route:
        return None
    return route if route.startswith("/") else "/" + route


def _user_id(request: Any) -> str | None:
    """The id of the logged-in user, if the app has already loaded it. Django's ``request.user`` is lazy (the
    query only runs when somebody reads it): while nobody has, the user stays unknown, instead of the SDK
    starting a query (which cannot even run in an async view)."""
    user = getattr(request, "__dict__", {}).get("user")
    if user is None:
        return None
    from django.utils.functional import LazyObject, empty

    if isinstance(user, LazyObject):
        user = object.__getattribute__(user, "_wrapped")
        if user is empty or user is None:
            return None
    if getattr(user, "is_authenticated", False) is not True:
        return None
    pk = getattr(user, "pk", None)
    return None if pk is None else str(pk)


def _connect(client: Client, signals: Any) -> Callable[[], None]:
    """Connects to ``got_request_exception``: called by ``fita.init`` when the app imports Django."""
    signal = signals.got_request_exception
    uid = f"fita-{id(client)}"

    def receiver(sender: Any = None, request: Any = None, **kwargs: Any) -> None:
        # Django sends this signal without protection: nothing here may raise during the app's 500
        try:
            error = sys.exc_info()[1]
            if error is not None:
                client._capture_unhandled(error, "django", transaction=_route(request))
        except Exception:
            pass

    signal.connect(receiver, weak=False, dispatch_uid=uid)

    def undo() -> None:
        try:
            signal.disconnect(dispatch_uid=uid)
        except Exception:
            pass

    return undo


class FitaMiddleware:
    """The scope of each request (the user and the flags) and the trace's span."""

    sync_capable = True
    async_capable = True

    def __init__(self, get_response: Callable[[Any], Any]) -> None:
        from asgiref.sync import iscoroutinefunction, markcoroutinefunction

        self.get_response = get_response
        self._async = iscoroutinefunction(get_response)
        if self._async:
            markcoroutinefunction(self)

    def __call__(self, request: Any) -> Any:
        if self._async:
            return self.__acall__(request)
        client = current_client()
        if not client._enabled:
            return self.get_response(request)
        state = _begin(client, request)
        response = None
        error: BaseException | None = None
        try:
            response = self.get_response(request)
            return response
        except BaseException as e:
            error = e
            raise
        finally:
            _end(client, request, state, response, error)

    async def __acall__(self, request: Any) -> Any:
        client = current_client()
        if not client._enabled:
            return await self.get_response(request)
        _requests.watch_loop()
        state = _begin(client, request)
        response = None
        error: BaseException | None = None
        try:
            response = await self.get_response(request)
            return response
        except BaseException as e:
            error = e
            raise
        finally:
            _end(client, request, state, response, error)


def _holder(request: Any) -> Any:
    """Where the request's measurement lives: ASGI's ``scope``, or WSGI's ``environ``."""
    return getattr(request, "scope", None) or getattr(request, "META", None)


def _begin(client: Any, request: Any) -> tuple[Any, Any, Any]:
    measure = _requests.begin(client, _holder(request), getattr(request, "method", None))
    traced = _bridge.traced(lambda t: t.begin_wsgi(getattr(request, "META", None)))
    token = client._enter_request(
        lambda: _user_id(request),
        agent=_requests.user_agent(_holder(request)),
        method=getattr(request, "method", None),
        route=lambda: _route(request),
    )
    return token, traced, measure


def _end(client: Any, request: Any, state: tuple[Any, Any, Any], response: Any, error: BaseException | None) -> None:
    token, traced, measure = state
    client._exit_request(token, error)
    route = _route(request)
    status = getattr(response, "status_code", None)
    status = status if isinstance(status, int) else None
    _requests.route(_holder(request), route)
    if measure is not None:
        # a client that gave up (the task cancelled on ASGI) leaves no status
        measure.status = 500 if status is None and isinstance(error, Exception) else status
        # the duration runs until the server closes the response, with the body already sent
        _requests.end_with(measure, getattr(response, "_resource_closers", None))
    if traced is None:
        return
    if route:
        _bridge.traced(lambda t: t.route(traced, route))
    _bridge.traced(lambda t: t.end(traced, status, error))
