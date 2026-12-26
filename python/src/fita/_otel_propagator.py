"""The ``traceparent`` in the app's outgoing calls: only to the addresses the app named
(``trace_propagation_targets``, in ``fita.init``), and to none before it. OpenTelemetry's own propagator sends it to
every address, and the trace's id would go to every company the app calls. What is not an HTTP call keeps it: a job
in the app's own queue continues the trace of the request that queued it."""

from __future__ import annotations

from typing import Any

from opentelemetry import trace
from opentelemetry.context import Context
from opentelemetry.propagators.textmap import Getter, Setter, TextMapPropagator, default_getter, default_setter
from opentelemetry.trace import SpanKind

from . import _bridge


def _is_outside(context: Context | None) -> bool:
    """Whether the active span is an HTTP call to an address that does not get the header."""
    span: Any = trace.get_current_span(context)
    if getattr(span, "kind", None) is not SpanKind.CLIENT:
        return False
    attributes = getattr(span, "attributes", None) or {}
    url = attributes.get("url.full", attributes.get("http.url"))
    if url is None and "http.request.method" not in attributes and "http.method" not in attributes:
        return False
    sink = _bridge.sink
    return sink is None or not sink.is_target(url)


class FitaPropagator(TextMapPropagator):
    """The app's propagator, which stays quiet in a call to an outside address."""

    def __init__(self, inner: TextMapPropagator) -> None:
        self.inner = inner

    @property
    def fields(self) -> set[str]:
        return self.inner.fields

    def extract(self, carrier: Any, context: Context | None = None, getter: Getter[Any] = default_getter) -> Context:
        return self.inner.extract(carrier, context, getter)

    def inject(self, carrier: Any, context: Context | None = None, setter: Setter[Any] = default_setter) -> None:
        try:
            outside = _is_outside(context)
        except Exception:
            outside = True
        if not outside:
            self.inner.inject(carrier, context, setter)
