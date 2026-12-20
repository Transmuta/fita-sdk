"""Where the main package meets the tracing one (``fita.tracing``).

The main package does not import OpenTelemetry: when traces are on, ``fita._otel`` puts ``tracing`` here
(which span is active, and what to put on it), and the client puts ``sink`` (the queue, the redaction and
what the service is). Without traces, ``tracing`` is ``None``, and ``traced`` and ``quiet`` go on without it.
"""

from __future__ import annotations

import threading
from collections.abc import Callable
from typing import Any, Protocol, TypeVar

T = TypeVar("T")


class TracingBridge(Protocol):
    """What traces offer to the main package and to the framework integrations."""

    def current(self) -> tuple[str, str] | None:
        """The ``(trace_id, span_id)`` of the active span, or ``None``."""

    def on_flag(self, name: str, variant: str) -> None:
        """Puts the variant on the active span and on the request's root span."""

    def on_user(self, id: str) -> None:
        """Puts the user on the active span and on the request's root span."""

    def on_error(self, error: object) -> None:
        """Records the error on the active span."""

    def suppress(self, fn: Callable[..., T], *args: Any) -> T:
        """Runs ``fn`` outside tracing: the SDK's own requests do not become spans."""

    def flush(self) -> None:
        """Delivers the spans that were waiting for ``fita.init``."""

    def begin_wsgi(self, environ: Any) -> Any:
        """Opens the server span of a request, from the ``environ`` (or Django's ``request.META``), and
        leaves it active. ``None`` when there is already an active server span (something outside already
        traces the request) or tracing is off."""

    def route(self, request: Any, route: str) -> None:
        """The route of the request (``/orders/{id}``): the span name and ``http.route``."""

    def end(self, request: Any, status: int | None, error: BaseException | None) -> None:
        """Closes the span opened by ``begin_*``, with the response status or the error."""


class SpanSink(Protocol):
    """What the main package offers to traces."""

    def send_spans(self, resource_spans: dict[str, Any]) -> None:
        """Puts an OTLP ``resourceSpans`` in the traces queue."""

    def clean(self, attributes: dict[str, Any]) -> dict[str, Any]:
        """The attributes after redaction (``fita._redact``)."""

    def resource(self) -> dict[str, str | None]:
        """Who is sending: ``service``, ``env`` and ``release``."""

    def sample_rate(self) -> float | None:
        """The ``sample_rate`` from ``fita.init`` (or from ``FITA_SAMPLE_RATE``), or ``None``."""

    def warn(self, topic: str, message: str) -> None:
        """A warning on stderr, at most one per minute for each topic."""


# ``own.sending``: this thread is inside one of the SDK's own requests, which never becomes a span. This is
# how the ``urllib`` instrumentation knows about a request that started before traces were turned on.
own = threading.local()

tracing: TracingBridge | None = None
sink: SpanSink | None = None


def traced(fn: Callable[[TracingBridge], T]) -> T | None:
    """The result of ``fn`` with traces on, or ``None``. A defect in them never reaches the app."""
    t = tracing
    if t is None:
        return None
    try:
        return fn(t)
    except Exception:
        return None


def quiet(fn: Callable[..., T], *args: Any) -> T:
    """Runs the SDK's own request outside tracing: without this, each request would become a span, which
    would become another request."""
    t = tracing
    own.sending = True
    try:
        return fn(*args) if t is None else t.suppress(fn, *args)
    finally:
        own.sending = False
