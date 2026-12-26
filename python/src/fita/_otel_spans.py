"""What server and client spans share: whether tracing is on, and how a span keeps the status and the error
and ends. Nothing here raises in the app."""

from __future__ import annotations

from typing import Any
from urllib.parse import urlsplit

from opentelemetry import context as otel_context
from opentelemetry import trace
from opentelemetry.context import _SUPPRESS_HTTP_INSTRUMENTATION_KEY, _SUPPRESS_INSTRUMENTATION_KEY
from opentelemetry.trace import SpanKind, Status, StatusCode

from ._errors import stack_text
from ._otel_processor import FitaProcessor
from ._text import error_text


class State:
    """Tracing turned on."""

    def __init__(self, tracer: trace.Tracer, processor: FitaProcessor) -> None:
        self.tracer = tracer
        self.processor = processor


_state: State | None = None


def switch(state: State | None, only: State | None = None) -> None:
    """Makes ``state`` the current one. With ``only``, just if the current one is that: turning one off does not
    take down the one turned on after it."""
    global _state
    if only is None or _state is only:
        _state = state


def active() -> State | None:
    """The tracing state, if it is on and applies to what is running now."""
    state = _state
    if state is None or not state.processor.enabled or _suppressed():
        return None
    return state


def active_for_server() -> State | None:
    """The same, for an incoming request: one that already has a server span (from the app's own OpenTelemetry,
    or from an outer Fita layer) does not get a second one."""
    state = active()
    if state is None:
        return None
    span = trace.get_current_span()
    inside = span.is_recording() and getattr(span, "kind", None) is SpanKind.SERVER
    return None if inside else state


def _suppressed() -> bool:
    return bool(
        otel_context.get_value(_SUPPRESS_INSTRUMENTATION_KEY)
        or otel_context.get_value(_SUPPRESS_HTTP_INSTRUMENTATION_KEY)
    )


def suppress() -> Any:
    """Silences all instrumentation in the current context. Returns what ``detach`` needs."""
    ctx = otel_context.set_value(_SUPPRESS_INSTRUMENTATION_KEY, True)
    return otel_context.attach(otel_context.set_value(_SUPPRESS_HTTP_INSTRUMENTATION_KEY, True, ctx))


def activate(span: trace.Span) -> Any:
    """Makes the span active. Returns what ``detach`` needs."""
    return otel_context.attach(trace.set_span_in_context(span))


def deactivate(token: Any) -> None:
    """Undoes ``activate``. When the block ended in another context (a generator closed by another task), there is
    nothing to undo, and OpenTelemetry's ``detach`` would write an error to the app's log."""
    try:
        token.var.reset(token)
    except ValueError:
        pass


def _exception_attributes(error: BaseException) -> dict[str, Any]:
    kind = type(error)
    name = kind.__qualname__ if kind.__module__ == "builtins" else f"{kind.__module__}.{kind.__qualname__}"
    return {
        "exception.type": name,
        "exception.message": error_text(error),
        "exception.stacktrace": stack_text(error),
    }


def fail(span: Any, error: object) -> None:
    """Records the error on the span. The stack goes without source code, as in the rest of the SDK
    (OpenTelemetry Python's ``record_exception`` would write the lines of the file)."""
    try:
        if isinstance(error, BaseException):
            span.add_event("exception", _exception_attributes(error))
        span.set_status(Status(StatusCode.ERROR, error_text(error)))
    except Exception:
        pass


def mark_status(span: Any, code: int, error_from: int) -> None:
    """Puts the HTTP status on the span, which is an error from ``error_from`` up."""
    span.set_attribute("http.response.status_code", code)
    current = getattr(span, "status", None)
    if code >= error_from and (current is None or current.status_code is StatusCode.UNSET):
        span.set_status(Status(StatusCode.ERROR))


def end(span: Any) -> None:
    """Ends the span, only once."""
    try:
        if span.is_recording():
            span.end()
    except Exception:
        pass


def host_port(value: str) -> tuple[str, int | None]:
    """The name and the port of a ``Host``."""
    try:
        parsed = urlsplit(f"//{value}")
        return parsed.hostname or value, parsed.port
    except ValueError:
        return value, None
