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

from collections.abc import Callable, Mapping
from typing import Any

from opentelemetry import context as otel_context
from opentelemetry import propagate, trace
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.trace import SpanKind, format_span_id, format_trace_id

from . import _bridge, _otel_server
from ._otel_client import instrument_libraries, instrument_urllib
from ._otel_processor import FitaProcessor
from ._otel_propagator import FitaPropagator
from ._otel_sampling import FitaSampler, rate_source
from ._otel_spans import State, activate, active, deactivate, end, fail, suppress, switch
from ._version import VERSION

SCOPE = "fita.tracing"


class _Bridge:
    """Traces turned on, for the main package and the integrations (``fita._bridge.TracingBridge``)."""

    def __init__(self, state: State, instrumented: set[str]) -> None:
        self._state = state
        self._processor = state.processor
        # the queues whose jobs the app's OpenTelemetry instrumentation already traces
        self._instrumented = instrumented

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

    def start_span(self, name: str, attributes: Mapping[str, Any]) -> Any:
        return self._state.tracer.start_span(name, attributes=dict(attributes)) if active() is self._state else None

    def start_job(self, name: str, system: str, attributes: Mapping[str, Any], carrier: Any) -> Any:
        if active() is not self._state or system in self._instrumented:
            return None
        parent = propagate.extract(carrier if isinstance(carrier, dict) else {})
        kind = {"messaging.system": system, "messaging.operation.type": "process"}
        return self._state.tracer.start_span(
            name, context=parent, kind=SpanKind.CONSUMER, attributes={**kind, **attributes}
        )

    def enter_span(self, span: Any) -> Any:
        return activate(span)

    def leave_span(self, token: Any) -> None:
        deactivate(token)

    def end_span(self, span: Any, error: BaseException | None) -> None:
        if error is not None:
            fail(span, error)
        end(span)

    def inject(self, system: str) -> dict[str, str]:
        carrier: dict[str, str] = {}
        if active() is self._state and system not in self._instrumented and self.current() is not None:
            propagate.inject(carrier)
        return carrier

    def around(self) -> Any:
        return otel_context.get_current() if self.current() is not None else None

    def enter_around(self, around: Any) -> Any:
        return otel_context.attach(around)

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
    provider, ours = _provider(sample_rate)
    undo_propagator = _limit_propagation() if ours else None
    provider.add_span_processor(processor)
    state = State(provider.get_tracer(SCOPE, VERSION), processor)
    switch(state)
    undo_urllib = instrument_urllib(state)
    libraries = instrument_libraries(provider, instrumentations)
    bridge = _bridge.tracing = _Bridge(state, {_system(instrumentation) for instrumentation in libraries})

    def stop() -> None:
        processor.flush_waiting()
        processor.enabled = False
        undo_urllib()
        if undo_propagator is not None:
            undo_propagator()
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


def _system(instrumentation: Any) -> str:
    """The library an OpenTelemetry instrumentation is for: ``opentelemetry.instrumentation.celery`` → ``celery``."""
    return type(instrumentation).__module__.rpartition("instrumentation.")[2].split(".")[0]


def _limit_propagation() -> Callable[[], None]:
    """The ``traceparent`` only to the app's addresses. With an OpenTelemetry of the app's own, how it propagates is
    the app's."""
    ours = FitaPropagator(propagate.get_global_textmap())
    propagate.set_global_textmap(ours)

    def undo() -> None:
        if propagate.get_global_textmap() is ours:
            propagate.set_global_textmap(ours.inner)

    return undo


# the setup Fita created, which OpenTelemetry does not let anybody replace afterwards
_created: TracerProvider | None = None


def _provider(sample_rate: float | None) -> tuple[TracerProvider, bool]:
    """The OpenTelemetry setup the app already has, in which case Fita joins as one more destination and the
    app's sampling applies; or a new one, with Fita's sampling. And whether it is Fita's."""
    global _created
    current = trace.get_tracer_provider()
    if isinstance(current, TracerProvider):
        return current, current is _created
    provider = TracerProvider(sampler=FitaSampler(rate_source(sample_rate)), shutdown_on_exit=False)
    if isinstance(current, trace.ProxyTracerProvider):
        trace.set_tracer_provider(provider)
        _created = provider
    return provider, True
