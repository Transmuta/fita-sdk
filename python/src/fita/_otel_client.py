"""Client spans: each call that leaves the app.

The one for ``urllib`` is Fita's, with the ``traceparent`` in the request. Those of other libraries
(``requests``, ``httpx``, ``urllib3``, psycopg, SQLAlchemy, Redis…) come from OpenTelemetry's own
instrumentations installed in the app, which turn on by themselves.
"""

from __future__ import annotations

import functools
import os
import urllib.request
from collections.abc import Callable, Iterable
from importlib.metadata import entry_points
from typing import Any
from urllib.parse import urlsplit

from opentelemetry import context as otel_context
from opentelemetry import propagate
from opentelemetry.trace import SpanKind

from . import _bridge
from ._otel_spans import State, activate, active, end, fail, mark_status

# The OpenTelemetry instrumentations that Fita does on its own: the server span of Django, Flask and Starlette
# (with the user and the flags on the root span) and ``urllib``. Turning both on would make two spans for the
# same request.
OURS = frozenset({"django", "flask", "fastapi", "starlette", "urllib"})

_DEFAULT_PORTS = {"http": 80, "https": 443}

# Every ``urllib`` call goes through this class's ``_open``, including calls from an opener the app built and
# each step of a redirect. It is not public API, so it is typed as ``Any``.
_opener: Any = urllib.request.OpenerDirector


def instrument_urllib(state: State) -> Callable[[], None]:
    """Each call through ``urllib`` becomes a client span. Returns the function that turns it off."""
    current = _opener._open
    original = getattr(current, "_fita_original", current)

    @functools.wraps(original)
    def _open(self: Any, req: Any, data: Any = None) -> Any:
        if getattr(_bridge.own, "sending", False) or active() is not state:
            return original(self, req, data)
        try:
            span = state.tracer.start_span(req.get_method(), kind=SpanKind.CLIENT, attributes=_attributes(req))
        except Exception:
            return original(self, req, data)
        token = activate(span)
        try:
            _inject(req)
            response = original(self, req, data)
            _status(span, response)
            return response
        except BaseException as error:
            fail(span, error)
            raise
        finally:
            otel_context.detach(token)
            end(span)

    _open._fita_original = original  # type: ignore[attr-defined]
    _opener._open = _open

    def undo() -> None:
        if _opener._open is _open:
            _opener._open = original

    return undo


def _attributes(req: Any) -> dict[str, Any]:
    url = req.full_url
    attrs: dict[str, Any] = {"http.request.method": req.get_method(), "url.full": url}
    parsed = urlsplit(url)
    if parsed.hostname:
        attrs["server.address"] = parsed.hostname
    port = parsed.port or _DEFAULT_PORTS.get(parsed.scheme)
    if port:
        attrs["server.port"] = port
    return attrs


def _inject(req: Any) -> None:
    """Puts the ``traceparent`` in the request, outside the headers a redirect copies: each step carries the
    one of its own span."""
    try:
        carrier: dict[str, str] = {}
        propagate.inject(carrier)
        for name, value in carrier.items():
            req.add_unredirected_header(name, value)
    except Exception:
        pass


def _status(span: Any, response: Any) -> None:
    try:
        code = getattr(response, "status", None) or response.getcode()
        if isinstance(code, int):
            mark_status(span, code, 400)
    except Exception:
        pass


def instrument_libraries(provider: Any, explicit: Iterable[Any]) -> list[Any]:
    """Turns on the instrumentations the app passed to ``start`` (``explicit``) and the ones it has installed,
    found through the ``opentelemetry_instrumentor`` entry point group (the same one ``opentelemetry-instrument``
    uses), except those Fita does itself and those in ``OTEL_PYTHON_DISABLED_INSTRUMENTATIONS``. One that does
    not match the version of the installed library is silently left out. Returns the ones it turned on."""
    done: list[Any] = []
    for instrumentation in explicit:
        try:
            instrumentation.instrument(tracer_provider=provider)
            done.append(instrumentation)
        except Exception:
            pass
    disabled = {n.strip() for n in os.environ.get("OTEL_PYTHON_DISABLED_INSTRUMENTATIONS", "").split(",") if n.strip()}
    skip = OURS | disabled
    given = {type(i) for i in explicit}
    try:
        found = [ep for ep in entry_points(group="opentelemetry_instrumentor") if ep.name not in skip]
    except Exception:
        return done
    for entry in found:
        try:
            instrumentor = _load(entry, given)
            if instrumentor is None:
                continue
            instrumentor.instrument(tracer_provider=provider)
            if _is_on(instrumentor):
                done.append(instrumentor)
        except Exception:
            continue
    return done


def _load(entry: Any, given: set[type]) -> Any:
    """The instrumentation behind an entry point, if its library is installed, in the version it asks for, and
    nobody has turned it on yet."""
    conflicts, dist_conflicts = _conflict_checks()
    dist = getattr(entry, "dist", None)
    if dist is not None and dist_conflicts(dist):
        return None
    kind = entry.load()
    if kind in given:
        return None
    instrumentor = kind()
    # an instrumentation for a library the app does not have (the same package instruments two)
    if _is_on(instrumentor) or conflicts(instrumentor.instrumentation_dependencies()):
        return None
    return instrumentor


def _conflict_checks() -> tuple[Callable[[Any], Any], Callable[[Any], Any]]:
    """OpenTelemetry's version checks: one for the requested libraries and one for the instrumentation's
    package. On an OpenTelemetry version without them, nothing conflicts."""
    try:
        from opentelemetry.instrumentation.dependencies import get_dependency_conflicts, get_dist_dependency_conflicts
    except Exception:
        return (lambda wanted: None), (lambda dist: None)
    return get_dependency_conflicts, get_dist_dependency_conflicts


def _is_on(instrumentor: Any) -> bool:
    return bool(getattr(instrumentor, "_is_instrumented_by_opentelemetry", False))
