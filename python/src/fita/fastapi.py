"""Fita in FastAPI: the same ASGI middleware as Starlette's (``fita.starlette``).

::

    from fita.fastapi import FitaMiddleware

    app = FastAPI()
    app.add_middleware(FitaMiddleware)

A 500 becomes an error in Fita only once, with the route; each request has its own scope (the flags, and the
user from ``request.user`` when the app uses ``AuthenticationMiddleware``) and its duration in the metrics;
and, with traces on, each request becomes a trace. For a user the app finds through ``Depends``, use
``with fita.with_user(user.id):`` in the route.
"""

from __future__ import annotations

from .starlette import FitaMiddleware

__all__ = ["FitaMiddleware"]
