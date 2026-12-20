"""Traces through OpenTelemetry: only imported by ``fita.tracing``, with the extra installed. The ``_otel*``
modules are the only ones that import OpenTelemetry.

Here the parts come together (``start``) and talk to the main package (``_Bridge``, in ``fita._bridge``):
which span is active, the flag, the user and the error, and the SDK's own requests outside tracing. The parts:

- ``_otel_sampling``: the sampling of each trace;
- ``_otel_processor``: what goes right away, what waits and what is left out;
- ``_otel_export``: the span as OTLP in JSON, which goes out through the main package's queue, key and
  redaction;
- ``_otel_server`` and ``_otel_client``: the spans of incoming and outgoing requests;
- ``_otel_spans``: what those two share.
"""

from __future__ import annotations

from collections.abc import Callable
from typing import Any

from opentelemetry import context as otel_context
from opentelemetry import trace
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.trace import format_span_id, format_trace_id

from . import _bridge, _otel_server
from ._otel_client import instrument_libraries, instrument_urllib
from ._otel_processor import FitaProcessor
from ._otel_sampling import FitaSampler, rate_source
from ._otel_spans import State, fail, suppress, switch
from ._version import VERSION

SCOPE = "fita.tracing"


class _Bridge:
    """Traces turned on, for the main package and the integrations (``fita._bridge.TracingBridge``)."""

    def __init__(self, processor: FitaProcessor) -> None:
        self._processor = processor

    def current(self) -> tuple[str, str] | None:
        ctx = trace.get_current_span().get_span_context()
        if not ctx.is_valid:
            return None
        return format_trace_id(ctx.trace_id), format_span_id(ctx.span_id)

    def _on_active(self, fn: Callable[[Any], None]) -> None:
        """Runs ``fn`` on the active span and on the request's root span, which is the one the dashboard lists."""
        span = trace.get_current_span()
        if not span.is_recording():
            return
        fn(span)
        root = self._processor.root(span.get_span_context().trace_id)
        if root is not None and root is not span and root.is_recording():
            fn(root)

    def on_flag(self, name: str, variant: str) -> None:
        self._on_active(lambda span: span.set_attribute(f"flag.{name}", variant))

    def on_user(self, id: str) -> None:
        self._on_active(lambda span: span.set_attribute("enduser.id", id))

    def on_error(self, error: object) -> None:
        span = trace.get_current_span()
        if span.is_recording():
            fail(span, error)

    def suppress(self, fn: Callable[..., Any], *args: Any) -> Any:
        token = suppress()
        try:
            return fn(*args)
        finally:
            otel_context.detach(token)

    def flush(self) -> None:
        self._processor.flush_waiting()

    def begin_wsgi(self, environ: Any) -> Any:
        return _otel_server.begin_wsgi(environ)

    def route(self, request: Any, route: str) -> None:
        _otel_server.set_route(request, route)

    def end(self, request: Any, status: int | None, error: BaseException | None) -> None:
        _otel_server.finish(request, status, error)


def start(*, sample_rate: float | None, instrumentations: list[Any]) -> Callable[[], None]:
    """Turns tracing on and returns the function that turns it off."""
    processor = FitaProcessor()
    provider = _provider(sample_rate)
    provider.add_span_processor(processor)
    state = State(provider.get_tracer(SCOPE, VERSION), processor)
    switch(state)
    undo_urllib = instrument_urllib(state)
    libraries = instrument_libraries(provider, instrumentations)
    bridge = _bridge.tracing = _Bridge(processor)

    def stop() -> None:
        processor.flush_waiting()
        processor.enabled = False
        undo_urllib()
        for instrumentation in libraries:
            try:
                instrumentation.uninstrument()
            except Exception:
                pass
        if _bridge.tracing is bridge:
            _bridge.tracing = None
        switch(None, only=state)
        processor.shutdown()

    return stop


def _provider(sample_rate: float | None) -> TracerProvider:
    """The OpenTelemetry setup the app already has, in which case Fita joins as one more destination and the
    app's sampling applies; or a new one, with Fita's sampling."""
    current = trace.get_tracer_provider()
    if isinstance(current, TracerProvider):
        return current
    provider = TracerProvider(sampler=FitaSampler(rate_source(sample_rate)), shutdown_on_exit=False)
    if isinstance(current, trace.ProxyTracerProvider):
        trace.set_tracer_provider(provider)
    return provider
